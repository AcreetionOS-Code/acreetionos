#!/usr/bin/env lua
-- acreetionos-gpu-setup.lua — pick a safe Xorg video driver for this machine
--
-- why this exists: Xorg's autoconfiguration is optimistic. On a VM (QEMU
-- std-vga, virtio, vmware, vbox) or anything without a real GPU it guesses a
-- driver that doesn't accelerate, and Cinnamon comes up with the "Check your
-- video drivers" warning. When we don't find a real GPU with a working KMS
-- driver, we drop an explicit modesetting snippet into xorg.conf.d so Xorg
-- has a sane default instead of guessing. With a proper GPU (AMD/NVIDIA/
-- Intel + kernel DRM driver), the snippet is removed and Xorg autodetects.
--
-- Run by acreetionos-gpu-setup.service before display-manager.service, and
-- on the live ISO the same service runs before lightdm.

local CONF_DIR = "/etc/X11/xorg.conf.d"
local CONF     = CONF_DIR .. "/20-acreetionos-gpu.conf"

-- PCI display-controller class (0x0300xx = VGA, 0x0380xx = other display)
local function is_display_class(class)
    return class ~= nil and class:sub(1, 4) == "0x03"
end

-- Vendors we consider a real GPU
local GPU_VENDORS = {
    ["0x1002"] = "AMD",
    ["0x10de"] = "NVIDIA",
    ["0x8086"] = "Intel",
}

-- Kernel drivers that actually drive that GPU through DRM/KMS
local GPU_DRIVERS = {
    amdgpu = true, radeon = true,
    i915 = true, xe = true,
    nouveau = true,
    ["nvidia-drm"] = true, nvidia = true,
}

local function read_file(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local s = f:read("*l")
    f:close()
    return s
end

local function driver_of(devpath)
    local p = io.popen("readlink \"" .. devpath .. "/driver\" 2>/dev/null")
    if not p then return nil end
    local link = p:read("*l")
    p:close()
    if not link then return nil end
    return link:match("([^/]+)$")
end

local proper_gpu      = false
local proper_desc     = nil
local display_desc    = {}

local p = io.popen("ls /sys/bus/pci/devices 2>/dev/null")
if p then
    for dev in p:lines() do
        local base  = "/sys/bus/pci/devices/" .. dev
        local class = read_file(base .. "/class")
        if is_display_class(class) then
            local vendor = read_file(base .. "/vendor") or "?"
            local device = read_file(base .. "/device") or "?"
            local drv    = driver_of(base) or "none"
            display_desc[#display_desc + 1] = string.format("%s [%s:%s] driver=%s", dev, vendor, device, drv)
            if GPU_VENDORS[vendor] and GPU_DRIVERS[drv] then
                proper_gpu = true
                proper_desc = display_desc[#display_desc]
            end
        end
    end
    p:close()
end

if proper_gpu then
    -- real GPU with a kernel driver: let Xorg autodetect (amdgpu/i915/nouveau…)
    os.remove(CONF)
    io.stdout:write("acreetionos-gpu-setup: proper GPU found (" .. tostring(proper_desc) .. "), Xorg autodetect\n")
    os.exit(0)
end

-- No proper GPU: default to the modesetting driver so Xorg is predictable
os.execute("mkdir -p \"" .. CONF_DIR .. "\"")
local f = assert(io.open(CONF, "w"))
f:write("# Written by acreetionos-gpu-setup.lua — no proper GPU detected, so\n")
f:write("# Xorg is pinned to the modesetting driver instead of guessing.\n")
f:write("# (A real AMD/NVIDIA/Intel GPU with a KMS driver removes this file.)\n")
f:write("Section \"Device\"\n")
f:write("    Identifier \"AcreetionOS Modesetting\"\n")
f:write("    Driver \"modesetting\"\n")
f:write("EndSection\n")
f:close()

local desc = (#display_desc > 0) and table.concat(display_desc, "; ") or "no display controller detected"
io.stdout:write("acreetionos-gpu-setup: no proper GPU (" .. desc .. ") — falling back to modesetting\n")
os.exit(0)
