// Memory that a vCPU wrote and Visor released must be clean, so that macOS drops it under
// memory pressure instead of swapping it. Run by scripts/test-reclaim.sh.
#include "../../hv/visor_hv.h"
#include <Hypervisor/Hypervisor.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MB (1024ull * 1024)
#define PAGE 16384ull
static const uint64_t RAM = 0x40000000, CODE = 0x10000000, SIZE = 64 * MB;
static int failed;

static void check(int ok, const char *what) {
  printf("%s: %s\n", ok ? "ok" : "FAIL", what);
  if (!ok) failed = 1;
}

static void need(int ok, const char *what) {
  if (ok) return;
  printf("FAIL: %s: %s\n", what, vhv_last_error());
  exit(1);
}

// Writes the first word of each host page in [from, to) on the vCPU.
static void guest_write(int64_t cpu, uint64_t from, uint64_t to) {
  vhv_vcpu_set_reg(cpu, HV_REG_PC, CODE);
  vhv_vcpu_set_reg(cpu, HV_REG_CPSR, 0x3c5);
  vhv_vcpu_set_reg(cpu, HV_REG_X0, RAM + from);
  vhv_vcpu_set_reg(cpu, HV_REG_X1, RAM + to);
  vhv_vcpu_set_reg(cpu, HV_REG_X2, PAGE);
  for (int i = 0; i < 100; i++) {
    (void)vhv_vcpu_run(cpu);
    if (vhv_vcpu_get_reg(cpu, HV_REG_X0) >= RAM + to) return;
  }
  need(0, "the vCPU did not finish");
}

static uint64_t pages_with(unsigned char *at, uint64_t len, int flag) {
  uint64_t n = 0;
  for (uint64_t off = 0; off < len; off += PAGE) {
    int disp = 0;
    mach_vm_size_t count = 1;
    if (mach_vm_page_range_query(mach_task_self(), (mach_vm_address_t)(at + off), PAGE,
                                 (mach_vm_address_t)&disp, &count) != KERN_SUCCESS) {
      need(0, "mach_vm_page_range_query");
    }
    if (disp & flag) n++;
  }
  return n;
}

static uint64_t reusable(void) {
  task_vm_info_data_t info;
  mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
  task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &n);
  return info.reusable;
}

int main(void) {
  if (vhv_vm_create() != 0) {
    printf("skipped: no virtual machines here (%s)\n", vhv_last_error());
    return 0;
  }
  static const uint32_t code[] = {
      0xf9000000, // loop: str x0, [x0]
      0x8b020000, // add x0, x0, x2
      0xeb01001f, // cmp x0, x1
      0x54ffffa3, // b.lo loop
      0xd4000002, // hvc #0
  };
  int64_t text = vhv_mem_alloc(CODE, PAGE, 7), ram = vhv_mem_alloc(RAM, SIZE, 7);
  need(text > 0 && ram > 0, "vhv_mem_alloc");
  memcpy(vhv_mem_mut_bytes(text, 0, sizeof code).p, code, sizeof code);
  unsigned char *at = vhv_mem_mut_bytes(ram, 0, (int64_t)SIZE).p;
  int64_t cpu = vhv_vcpu_create();
  need(cpu > 0, "vhv_vcpu_create");

  // The second half is never written.
  const uint64_t half = SIZE / 2, pages = half / PAGE;
  guest_write(cpu, 0, half);
  check(pages_with(at, half, VM_PAGE_QUERY_PAGE_DIRTY) == pages, "pages the guest wrote are dirty");
  need(vhv_mem_madvise_dontneed(ram, 0, SIZE) == 0, "release");
  check(pages_with(at, half, VM_PAGE_QUERY_PAGE_DIRTY) == 0, "released pages are clean");
  check(pages_with(at + half, half, VM_PAGE_QUERY_PAGE_PRESENT) == 0, "the release allocates no page");
  check(reusable() < half / 4, "released pages are not mapped into this process");
  guest_write(cpu, 0, half);
  check(reusable() < half + half / 4, "a page that is used again counts once");
  check(*(uint64_t *)(at + 5 * PAGE) == RAM + 5 * PAGE, "the guest and the host see the same memory");
  return failed;
}
