# Server-only native builds

CPU-native builds (`-march=native`) are server-only. Never ship them.

Why: an artifact tuned for the build server's Xeon E5649 (Westmere, no AVX) is pinned to a 2010-era ISA, varies by build machine (non-reproducible), and runs slower on the modern CPUs everyone actually uses. Shipped builds stay on the generic baseline. Native-tuned builds are for local box-side work only.
