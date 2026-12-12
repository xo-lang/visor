# EDK2 XhciDxe Requirements: Setup IOC, xHC DevAddr, and Selective Config Endpoint

Observed 2026-12-12 while bringing up [usb/xhci.xo](../../usb/xhci.xo) under EDK2 `XhciDxe` / `UsbBusDxe` / `UsbKbDxe` (`edk2-stable202408`).

## Three Symptoms & Fixes

1. **`XhcControlTransfer: error - Device Error, transfer - 100` (`UsbEnumerateNewDev: failed to set device address`) without ringing `DB[slot]`**
   - **Cause:** On `TRB_ADDRESS_DEVICE` with `BSR=0`, `XhciDxe` reads `SlotContext.DevAddr` (bits `7:0` of DW3 in Output Device Context `DCBAA[slot] + 12`). Leaving `DevAddr = 0` copied from the Input Context causes `XhcBusDevAddrToSlotId` / address bookkeeping to reject `DeviceAddress = 0` with `EFI_USB_ERR_SYSTEM` (`0x100`).
   - **Fix:** Write `DevAddr = UInt32(comp_slot & 0xff)` along with `SlotState = 2` (`Addressed`) into Output Slot Context DW3.

2. **`XhcControlTransfer: error - Time out, transfer - 0` even after consuming Transfer Event for `TRB_STATUS`**
   - **Cause:** EDK2 `XhcCreateTransferTrb` sets `IOC = 1` (`bit 5`) on the `TRB_SETUP` stage TRB as well as `TRB_DATA` and `TRB_STATUS`, and `XhcCheckUrbResult` requires both `CheckedUrb->StartDone` (`TRBPtr == Urb->TrbStart`) and `CheckedUrb->EndDone` (`TRBPtr == Urb->TrbEnd`) before marking `Urb->Finished = TRUE`.
   - **Fix:** Process `IOC = 1` (`(ctrl & (1 << 5)) != 0`) uniformly on `TRB_SETUP`, `TRB_DATA`, and `TRB_STATUS` (plus `CC_SHORT_PACKET` when `ISP=1` and residual > 0 on `TRB_DATA`).

3. **`ASSERT [XhciDxe] ... XhciSched.c(461)` (`Not supported EPType 0x0!`) after `TRB_CONFIG_EP`**
   - **Cause:** `XhcSetConfigCmd` populates only the Slot Context (`bit 0`) and newly added endpoint contexts (e.g., `bit 3` = EP1 IN) in the Input Context, leaving `bit 1` (`EP0`) clear in `add_flags` and zeroed in memory. Blindly copying all 128 bytes of the Input Context overwrites `EP0` in the Output Device Context with zeros (`EPType = 0`).
   - **Fix:** Honor `add_flags` and `drop_flags` per DCI (`0..15`), preserving `EP0`, `DevAddr`, and setting active endpoint states (`DW0 & 7 = 1` Running). Also handle `TRB_EVAL_CTX` (`cmd=13`).
