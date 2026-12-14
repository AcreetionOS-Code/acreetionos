#!/usr/bin/env bash
# build.sh — clean the workspace and build the AcreetionOS ISO with mkarchiso.
#
# This replaces the old three-fragment setup (build.sh -> refresh.sh ->
# mkarchiso.sh). The clean and invoke steps live here now so there is
# one place that knows the label, output directory and pacman options;
# refresh.sh/mkarchiso.sh remain as thin wrappers for anything still
# calling them by name.
#
# Variant builds keep the interface documented in variants/README.md:
# variants/<tier>/<name>/profiledef.sh overrides base keys, its
# packages.x86_64 lines are appended, and its airootfs/ is layered on
# top for the duration of the build. Unlike the previous script, all
# three are restored on exit — success or failure — via trap, so a
# failed variant build cannot leave the base tree merged.
#
# usage:
#   ./build.sh                          clean, then build base AcreetionOS
#   ./build.sh my-cool-build            build an unofficial variant
#   ./build.sh kde-edition official     build an official variant
#   ./build.sh --no-clean               build without wiping work/ first
#   ./build.sh --clean-only             only wipe work/ and out/ (old refresh.sh)
#   ./build.sh --keep-work              keep work/ after a successful build
#   ./build.sh --dry-run                print the plan; change nothing
#
# flags may come before or after the variant name.

set -euo pipefail

# Everything is resolved from this script's location, not the caller's
# cwd: the old fragments used bare relative paths (work/, ../ISO, .)
# and would break — or wipe the wrong directory — from elsewhere.
ORIGINAL_ARGS=("$@")
SCRIPT_PATH="$(realpath -- "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(dirname -- "$SCRIPT_PATH")"
cd -- "$SCRIPT_DIR"

WORK_DIR="$SCRIPT_DIR/work"
OUT_DIR="$SCRIPT_DIR/out"
PACMAN_CONF="$SCRIPT_DIR/pacman.conf"
# Preserved from the old mkarchiso.sh (-o ../ISO): ISOs land beside the
# repo. Variants go to ../ISO/<variant-name>/ per variants/README.md,
# passed straight to mkarchiso — the old post-build move out of out/
# never fired because mkarchiso never wrote there.
ISO_OUT_BASE="$(realpath -m -- "$SCRIPT_DIR/../ISO")"
# Preserved from the old mkarchiso.sh; overrides profiledef.sh's dated
# label. Base builds only — see build_iso().
ISO_LABEL="AcreetionOS_XL"

CLEAN_ONLY=0
NO_CLEAN=0
KEEP_WORK=0
DRY_RUN=0
VARIANT_NAME=""
VARIANT_TIER=""
VARIANT_DIR=""
VARIANT_TIER_GIVEN=0
# Set once this run has made profiledef.sh/packages.x86_64 backups, so
# the EXIT trap only ever restores what this run changed.
BACKUPS_MADE=0
MKARCHISO=""
OVERLAY_BACKUP_DIR=""
OVERLAY_ADDED_FILES=""
OVERLAY_ADDED_DIRS=""

usage() {
    cat <<'EOF'
usage: ./build.sh [flags] [variant-name [official|unofficial]]

  (no variant)              build base AcreetionOS
  <variant>                 build variants/<tier>/<variant>
                            (tier defaults to the old unofficial-first lookup)
  --clean-only              wipe work/ and out/, then exit (old refresh.sh)
  --no-clean                do not wipe work/ before building (old mkarchiso.sh)
  --keep-work               keep work/ after a successful build
  --dry-run                 print the plan and mkarchiso command; change nothing
  -h, --help                this text

flags may come before or after the variant name. there is no -j flag:
mkarchiso has no jobs option, and the old refresh.sh ignored the -j
it was passed.
EOF
}

assign_positional() {
    if [[ -z $VARIANT_NAME ]]; then
        VARIANT_NAME="$1"
    elif [[ $VARIANT_TIER_GIVEN -eq 0 ]]; then
        VARIANT_TIER="$1"
        VARIANT_TIER_GIVEN=1
    else
        echo "error: unexpected argument '$1'" >&2
        echo "try './build.sh --help'" >&2
        exit 2
    fi
}

END_OF_FLAGS=0
while [[ $# -gt 0 ]]; do
    arg="$1"
    shift
    if [[ $END_OF_FLAGS -eq 1 ]]; then
        assign_positional "$arg"
        continue
    fi
    case "$arg" in
        -h|--help) usage; exit 0 ;;
        --clean-only) CLEAN_ONLY=1 ;;
        --no-clean) NO_CLEAN=1 ;;
        --keep-work) KEEP_WORK=1 ;;
        --dry-run) DRY_RUN=1 ;;
        --) END_OF_FLAGS=1 ;;
        -*)
            echo "error: unknown flag '$arg'" >&2
            if [[ $arg == -j* ]]; then
                echo "note: there is no -j option; mkarchiso has no jobs flag and the old refresh.sh ignored it" >&2
            fi
            usage >&2
            exit 2
            ;;
        *) assign_positional "$arg" ;;
    esac
done

if [[ -n $VARIANT_TIER && $VARIANT_TIER != unofficial && $VARIANT_TIER != official ]]; then
    echo "error: tier must be 'official' or 'unofficial'" >&2
    exit 2
fi
if [[ $CLEAN_ONLY -eq 1 && $NO_CLEAN -eq 1 ]]; then
    echo "error: --clean-only and --no-clean are mutually exclusive" >&2
    exit 2
fi
if [[ $CLEAN_ONLY -eq 1 && -n $VARIANT_NAME ]]; then
    echo "error: --clean-only cannot be combined with a variant name" >&2
    exit 2
fi

# An explicit tier means that tier's directory only; an omitted tier
# keeps the old unofficial-then-official lookup. Read-only, so this
# runs before the privilege re-exec below — a typo should not cost a
# password prompt.
if [[ -n $VARIANT_NAME ]]; then
    if [[ $VARIANT_TIER_GIVEN -eq 1 ]]; then
        VARIANT_DIR="$SCRIPT_DIR/variants/$VARIANT_TIER/$VARIANT_NAME"
        if [[ ! -d $VARIANT_DIR ]]; then
            echo "error: variant '$VARIANT_NAME' not found in variants/$VARIANT_TIER/" >&2
            echo "run './init-variant.sh $VARIANT_NAME $VARIANT_TIER' to create it first" >&2
            exit 1
        fi
    elif [[ -d $SCRIPT_DIR/variants/unofficial/$VARIANT_NAME ]]; then
        VARIANT_DIR="$SCRIPT_DIR/variants/unofficial/$VARIANT_NAME"
        VARIANT_TIER="unofficial"
    elif [[ -d $SCRIPT_DIR/variants/official/$VARIANT_NAME ]]; then
        VARIANT_DIR="$SCRIPT_DIR/variants/official/$VARIANT_NAME"
        VARIANT_TIER="official"
    else
        echo "error: variant '$VARIANT_NAME' not found in variants/unofficial/ or variants/official/" >&2
        echo "run './init-variant.sh $VARIANT_NAME' to create it first" >&2
        exit 1
    fi
    echo "  building variant: $VARIANT_NAME (${VARIANT_DIR#"$SCRIPT_DIR"/})"
fi

# mkarchiso refuses non-root (EUID check in both the vendored and the
# system build), and work/ ends up root-owned so the pre-clean needs
# root too. Re-exec through sudo, rather than making the caller
# remember; --help above and --dry-run never reach here.
# Note the quoted command name: podman/podman_build_script.sh runs a
# sed expression over this file that deletes sudo-invocations before
# executing it as root in a container. Quoted, that pattern never
# literally occurs in this line, and inside the container we are
# already root so this branch is skipped anyway.
if [[ $DRY_RUN -eq 0 && $EUID -ne 0 ]]; then
    exec "sudo" "$SCRIPT_PATH" "${ORIGINAL_ARGS[@]}"
fi

restore_variant_state() {
    # Undo this run's variant merge. Every command is guarded/no-op
    # when its piece was never applied, so this is safe to run from
    # the EXIT trap on every path, including --clean-only.
    if [[ $BACKUPS_MADE -eq 1 ]]; then
        if [[ -f $SCRIPT_DIR/profiledef.sh.bak ]]; then
            mv -f -- "$SCRIPT_DIR/profiledef.sh.bak" "$SCRIPT_DIR/profiledef.sh"
        fi
        if [[ -f $SCRIPT_DIR/packages.x86_64.bak ]]; then
            mv -f -- "$SCRIPT_DIR/packages.x86_64.bak" "$SCRIPT_DIR/packages.x86_64"
        fi
    fi
    if [[ -n $OVERLAY_BACKUP_DIR && -d $OVERLAY_BACKUP_DIR ]]; then
        if [[ -f $OVERLAY_ADDED_FILES ]]; then
            while IFS= read -r -d '' rel; do
                rm -f -- "$SCRIPT_DIR/airootfs/$rel"
            done < "$OVERLAY_ADDED_FILES"
        fi
        while IFS= read -r -d '' rel; do
            rel="${rel#./}"
            mkdir -p -- "$SCRIPT_DIR/airootfs/$(dirname -- "$rel")"
            cp -fp -- "$OVERLAY_BACKUP_DIR/$rel" "$SCRIPT_DIR/airootfs/$rel"
        done < <(cd "$OVERLAY_BACKUP_DIR" && find . -type f -print0)
        if [[ -f $OVERLAY_ADDED_DIRS ]]; then
            # Deepest-first: parent dirs were recorded before their
            # children. rmdir only removes empty dirs, so this can
            # never delete pre-existing content.
            local -a added_dirs=()
            mapfile -d '' -t added_dirs < "$OVERLAY_ADDED_DIRS"
            local i
            for (( i=${#added_dirs[@]} - 1; i >= 0; i-- )); do
                rmdir -- "$SCRIPT_DIR/airootfs/${added_dirs[i]}" 2>/dev/null || true
            done
        fi
        rm -rf -- "$OVERLAY_BACKUP_DIR" "$OVERLAY_ADDED_FILES" "$OVERLAY_ADDED_DIRS"
        OVERLAY_BACKUP_DIR=""
        OVERLAY_ADDED_FILES=""
        OVERLAY_ADDED_DIRS=""
    fi
}

cleanup_on_exit() {
    local rc=$?
    restore_variant_state || true
    exit "$rc"
}
trap cleanup_on_exit EXIT

resolve_mkarchiso() {
    MKARCHISO=""
    if command -v mkarchiso >/dev/null 2>&1; then
        MKARCHISO="$(command -v mkarchiso)"
        return 0
    fi
    # The re-exec above goes through sudo, which resets PATH to
    # secure_path and drops ~/bin — where this machine's mkarchiso
    # actually lives. SUDO_USER survives that re-exec and names the
    # invoking user, so their bin dir can be found again.
    local user_home=""
    if [[ -n ${SUDO_USER:-} ]]; then
        user_home="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
    fi
    if [[ -n $user_home && -x $user_home/bin/mkarchiso ]]; then
        MKARCHISO="$user_home/bin/mkarchiso"
        return 0
    fi
    # Last resort only: the vendored copy in the repo root. Said out
    # loud, because it is not necessarily the version PATH would have
    # given us before privileges got in the way.
    if [[ -x $SCRIPT_DIR/mkarchiso ]]; then
        MKARCHISO="$SCRIPT_DIR/mkarchiso"
        echo "  note: mkarchiso not in PATH; using vendored $MKARCHISO" >&2
        return 0
    fi
    return 1
}

preflight() {
    # Runs before anything is mutated. --dry-run only warns: showing
    # the would-be command is the point even on a box without archiso.
    # --clean-only needs none of this: wiping work/ on a broken tree
    # is exactly what it is for.
    local missing=0
    if [[ $CLEAN_ONLY -eq 0 && ! -f $PACMAN_CONF ]]; then
        echo "error: pacman.conf not found at $PACMAN_CONF" >&2
        missing=1
    fi
    if [[ $CLEAN_ONLY -eq 0 && ! -f $SCRIPT_DIR/profiledef.sh ]]; then
        echo "error: profiledef.sh not found at $SCRIPT_DIR/profiledef.sh" >&2
        missing=1
    fi
    if [[ $CLEAN_ONLY -eq 0 ]] && ! resolve_mkarchiso; then
        echo "error: mkarchiso not found in PATH (install archiso)" >&2
        missing=1
    fi
    if [[ $missing -eq 1 ]]; then
        if [[ $DRY_RUN -eq 1 ]]; then
            echo "  [dry-run] continuing despite the above" >&2
            return 0
        fi
        exit 1
    fi
}

clean_workspace() {
    # Same targets as the old refresh.sh. ISO_OUT_BASE is deliberately
    # not wiped: mkarchiso overwrites its ISO there, and removing
    # ../ISO wholesale could take unrelated ISOs with it.
    if [[ $DRY_RUN -eq 1 ]]; then
        printf '  [dry-run] rm -rf %q %q\n' "$WORK_DIR" "$OUT_DIR"
        return 0
    fi
    echo "  cleaning workspace..."
    rm -rf -- "$WORK_DIR" "$OUT_DIR"
}

apply_variant_overlay() {
    local src="$VARIANT_DIR/airootfs"
    [[ -d $src ]] || return 0
    # Regular files only: the base airootfs provides its own directory
    # skeleton, and symlinks/empty dirs in an overlay are not layered.
    if [[ -z $(find "$src" -type f -print -quit) ]]; then
        return 0
    fi
    echo "  merging variant airootfs overlay..."
    OVERLAY_BACKUP_DIR="$(mktemp -d)"
    OVERLAY_ADDED_FILES="$(mktemp)"
    OVERLAY_ADDED_DIRS="$(mktemp)"
    local rel dest parent part cur
    local -a parts=()
    while IFS= read -r -d '' rel; do
        rel="${rel#./}"
        dest="$SCRIPT_DIR/airootfs/$rel"
        parent="$(dirname -- "$rel")"
        if [[ $parent != "." ]]; then
            # Remember which parent dirs do not exist yet so restore
            # can prune them again afterwards.
            cur="$SCRIPT_DIR/airootfs"
            IFS='/' read -r -a parts <<< "$parent"
            for part in "${parts[@]}"; do
                cur="$cur/$part"
                if [[ ! -d $cur ]]; then
                    printf '%s\0' "${cur#"$SCRIPT_DIR"/airootfs/}" >> "$OVERLAY_ADDED_DIRS"
                fi
            done
        fi
        mkdir -p -- "$(dirname -- "$dest")"
        if [[ -e $dest || -L $dest ]]; then
            mkdir -p -- "$OVERLAY_BACKUP_DIR/$(dirname -- "$rel")"
            cp -fp -- "$dest" "$OVERLAY_BACKUP_DIR/$rel"
        else
            printf '%s\0' "$rel" >> "$OVERLAY_ADDED_FILES"
        fi
        cp -fp -- "$src/$rel" "$dest"
    done < <(cd "$src" && find . -type f -print0)
}

merge_variant() {
    if [[ $DRY_RUN -eq 1 ]]; then
        echo "  [dry-run] would back up profiledef.sh and packages.x86_64 first"
        if [[ -f $VARIANT_DIR/profiledef.sh ]]; then
            echo "  [dry-run] would merge $VARIANT_DIR/profiledef.sh over the base (keys present in both only)"
        fi
        if [[ -f $VARIANT_DIR/packages.x86_64 ]]; then
            echo "  [dry-run] would append $VARIANT_DIR/packages.x86_64 (comments/blanks stripped) to packages.x86_64"
        fi
        if [[ -d $VARIANT_DIR/airootfs ]]; then
            echo "  [dry-run] would layer these overlay files from $VARIANT_DIR/airootfs/:"
            (cd "$VARIANT_DIR/airootfs" && find . -type f -print | sed 's|^.*|    &|')
        fi
        echo "  [dry-run] all of the above would be restored on exit"
        return 0
    fi

    # A previous run killed before its EXIT trap could fire (kill -9,
    # power loss) leaves .bak files beside an already-merged tree.
    # Restore those first so the backups below are of the true base
    # files, not of an earlier variant's merge. Overlay files from
    # such a run cannot be healed this way — the record of what was
    # added died with that process — so check airootfs/ after one.
    if [[ -f $SCRIPT_DIR/profiledef.sh.bak || -f $SCRIPT_DIR/packages.x86_64.bak ]]; then
        echo "  note: restoring leftover .bak files from an interrupted variant build"
        if [[ -f $SCRIPT_DIR/profiledef.sh.bak ]]; then
            mv -f -- "$SCRIPT_DIR/profiledef.sh.bak" "$SCRIPT_DIR/profiledef.sh"
        fi
        if [[ -f $SCRIPT_DIR/packages.x86_64.bak ]]; then
            mv -f -- "$SCRIPT_DIR/packages.x86_64.bak" "$SCRIPT_DIR/packages.x86_64"
        fi
    fi
    cp -fp -- profiledef.sh profiledef.sh.bak
    cp -fp -- packages.x86_64 packages.x86_64.bak
    BACKUPS_MADE=1

    if [[ -f $VARIANT_DIR/profiledef.sh ]]; then
        echo "  merging variant profiledef.sh..."
        # One awk pass replaces whole lines for keys present in both
        # files. The old per-key sed broke on values containing | or
        # & (variant values carry quotes and $(...) expansions).
        awk '
            FNR == NR { if ($0 ~ /^[A-Za-z_][A-Za-z0-9_]*=/) { k = $0; sub(/=.*/, "", k); ov[k] = $0 } next }
            { k = $0; sub(/=.*/, "", k); print (k in ov ? ov[k] : $0) }
        ' "$VARIANT_DIR/profiledef.sh" profiledef.sh > profiledef.sh.merged
        mv -f -- profiledef.sh.merged profiledef.sh
    fi

    if [[ -f $VARIANT_DIR/packages.x86_64 ]]; then
        echo "  merging variant packages..."
        # || true: grep exits 1 when a variant file filters down to
        # nothing, which is not an error here.
        { grep -v '^#' "$VARIANT_DIR/packages.x86_64" | grep -v '^$' >> packages.x86_64; } || true
    fi

    apply_variant_overlay
}

build_iso() {
    local out_dir="$ISO_OUT_BASE"
    if [[ -n $VARIANT_NAME ]]; then
        out_dir="$ISO_OUT_BASE/$VARIANT_NAME"
    fi

    # Fall back to the bare name for --dry-run display when preflight
    # could not resolve one; real builds exit in preflight instead.
    local -a cmd=("${MKARCHISO:-mkarchiso}" -v -C "$PACMAN_CONF" -w "$WORK_DIR" -o "$out_dir")
    # -L only for base builds: it overrides profiledef.sh's label, and
    # variant builds carry their own iso_label from the variant
    # profiledef.sh (scaffolded by init-variant.sh), which -L would
    # silently discard.
    if [[ -z $VARIANT_NAME ]]; then
        cmd+=(-L "$ISO_LABEL")
    fi
    cmd+=("$SCRIPT_DIR")

    if [[ $DRY_RUN -eq 1 ]]; then
        printf '  [dry-run] mkdir -p %q\n' "$out_dir"
        echo "  [dry-run] export PACMAN_OPTS=\"--overwrite '*'\""
        printf '  [dry-run]'
        local c
        for c in "${cmd[@]}"; do
            printf ' %q' "$c"
        done
        printf '\n'
        if [[ $KEEP_WORK -eq 0 ]]; then
            printf '  [dry-run] on success: rm -rf %q\n' "$WORK_DIR"
        fi
        return 0
    fi

    mkdir -p -- "$out_dir"
    # The old mkarchiso.sh passed this as mkarchiso argv ("export ..."
    # after the profile dir), where it was never parsed. It belongs in
    # the environment — though note this mkarchiso build contains no
    # reference to PACMAN_OPTS and ignores it today; pacman.conf's
    # Overwrite = * is what enforces overwrites. Kept so the intent
    # survives a mkarchiso swap.
    export PACMAN_OPTS="--overwrite '*'"
    echo "  building ISO in $out_dir..."
    if ! "${cmd[@]}"; then
        # Keep work/: it is the only record of how far the build got,
        # and the old script deleted it even here. Re-running with
        # --no-clean resumes from it.
        echo "error: mkarchiso failed; workspace kept at $WORK_DIR (re-run with --no-clean to resume)" >&2
        return 1
    fi
    # Only now is work/ disposable; the old script removed it after
    # failed builds too.
    if [[ $KEEP_WORK -eq 0 ]]; then
        rm -rf -- "$WORK_DIR"
    fi
    local iso=""
    for iso in "$out_dir"/*.iso; do
        if [[ -e $iso ]]; then
            echo "  ISO built: $iso"
        fi
    done
}

preflight

if [[ $CLEAN_ONLY -eq 1 ]]; then
    clean_workspace
    echo "  done!"
    exit 0
fi

# Clean before merging/building so a cleanup failure aborts before
# any source file is touched (the trap would restore either way).
if [[ $NO_CLEAN -eq 0 ]]; then
    clean_workspace
fi
if [[ -n $VARIANT_NAME ]]; then
    merge_variant
fi
build_iso
echo "  done!"
