# Apple Silicon `Hypervisor.framework` Probe: 4K Granule, Ad-Hoc Signing & Hardware TSO

Verified on **2026-12-12** on Apple M5 Ultra, macOS 27.2 (build `26B118`, `kern.hv_support=1`).

## Key Verified Capabilities

1. **Ad-hoc `Hypervisor.framework` signing (no root):**
   - Signing a native arm64 binary with `codesign --entitlements entitlements.plist --force -s -` (`com.apple.security.hypervisor = true`) succeeds with no Developer ID certificate and no root privileges, and runs EL1 guest VMs cleanly.
2. **4 KiB Page Granule Support:**
   - Guest `ID_AA64MMFR0_EL1 = 0x10000f100022` confirms hardware **4 KiB page granule** support inside `Hypervisor.framework` guests (required by Windows 11 ARM64 even though macOS host pages are 16 KiB).
3. **Hardware x86 Memory Ordering (TSO) per vCPU:**
   - Apple Silicon's hardware TSO bit (`ACTLR_EL1.EnTSO`, bit 1) is publicly accessible per vCPU since macOS 15—no private API or extra entitlement required:
     - **Host API:** `hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_ACTLR_EL1, 2)` (`HV_SYS_REG_ACTLR_EL1 = 0xc081`, documented in `hv_vcpu_types.h` as allowing only bit 1 `EnTSO`).
     - **Guest EL1:** `msr actlr_el1, x` with bit 1 set does not trap to the host (`EC=0x18`), sticks across reads (`0x2`), and clears cleanly (`0x0`).
   - Writing any bit other than bit 1 via the host API is rejected with `HV_BAD_ARGUMENT` (`0xfae94003`).

## Litmus Test Measurement (2 vCPUs, Normal WB Inner-Shareable, MMU On)

25,600,000 iterations × 3 runs per mode (writer `x=r; y=r`, reader `r1=y; r2=x`, no barriers; `bad` = `r1=new && r2=old`):

| Mode | Run 1 `bad` | Run 2 `bad` | Run 3 `bad` | Overlap (`r1=new`) |
| --- | ---: | ---: | ---: | --- |
| TSO off | 41,778 | 30,097 | 27,715 | ~10.5M–13.2M |
| Guest `MSR ACTLR_EL1` | 0 | 0 | 0 | ~12.3M–12.6M |
| Host `hv_vcpu_set_sys_reg` | 0 | 0 | 0 | ~11.2M–11.9M |

## Relevance to Visor & Open Follow-Up Checks

- Confirms zero-friction local dev loop for Stage 1 (`hv/` C shim + ad-hoc signing) and 4 KiB guest paging for Windows 11 ARM64.
- Opens an intriguing optimization/compatibility lever if Visor ever runs x86-64 emulators/JITs or tests TSO-sensitive workloads (not enabled by default for native ARM64 Windows until cost is measured).
- **Open experiments before relying on TSO in production:**
  1. Benchmark store-heavy workload overhead with TSO on vs. off.
  2. Long soak test (~60s) verifying `ACTLR_EL1.EnTSO` persists across P-core / E-core migrations.
  3. Verify EL0 userland ordering when EL1 toggles the bit.
