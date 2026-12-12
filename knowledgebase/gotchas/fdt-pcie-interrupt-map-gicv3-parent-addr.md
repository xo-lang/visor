# FDT PCIe `interrupt-map` Must Include 2 Parent Address Cells for GICv3

Status: Observed 2026-12-12

## Symptom

`dtc -I dtb -O dts` emitted `Warning (interrupt_map): /pcie@10000000:interrupt-map: Could not get phandle(4) node for (cell 14)`.

## Cause

Our GICv3 node (`/intc@8000000`) declares `#address-cells = <2>` and `#interrupt-cells = <3>`. Per the Devicetree Specification, every `interrupt-map` entry pointing to a parent interrupt controller must include the parent's `#address-cells` unit-address cells (`0, 0`) between the parent `phandle` and the parent interrupt specifier (`0, spi, flags`)—10 cells per entry, not 8.

## Fix / Workaround

Include two zero parent address cells (`0, 0`) after `phandle_gic` in each `interrupt-map` row in `board/fdt.xo`. Validate FDT changes with `dtc -I dtb -O dts` (zero warnings) in `scripts/test.sh`.
