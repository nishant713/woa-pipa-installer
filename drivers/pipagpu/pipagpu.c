/*
 * pipagpu - minimal boot-start CX/SMMU power helper for Xiaomi Pad 6 (pipa, SM8250-AC).
 *
 * Adapted from nishant713/woa-pipa-v2 drivers/pipagpu/pipagpu.c.
 *
 * On pipa, nothing powers the Adreno CX domain or GPU SMMU clock vote at boot, so
 * qcsmmu8250 hangs the bus when it touches MMU1 (0x03DA0000). This device-less
 * boot-start driver runs in Group="Base" (Start=0) before PnP starts qcsmmu8250
 * (Start=3), turns on the GCC GPU clocks, GPUCC AHB/CXO, GPU CX GDSC, SMMU clock
 * vote, remaining CX branches, GMU 200 MHz clock, and DDRSS GPU AXI clock, then
 * stays loaded.
 *
 * Intentionally omitted for clean Adreno650.sys installs:
 *   - No GX GDSC power-up and no MX/GFX RPMh votes (Adreno650.sys + GMU manage GX).
 *   - No ZapProbeThread / SMC thunk (used only by legacy Qualcomm qcdxkm8250).
 *   - No access to 0x03DA6000 (accessing that page hard-hangs pipa).
 */
#include <ntddk.h>

#define LOG(fmt, ...) DbgPrintEx(DPFLTR_IHVDRIVER_ID, DPFLTR_ERROR_LEVEL, "pipagpu: " fmt "\n", __VA_ARGS__)

static PUCHAR MapIo(ULONGLONG pa, SIZE_T len)
{
    PHYSICAL_ADDRESS a;
    a.QuadPart = (LONGLONG)pa;
    return (PUCHAR)MmMapIoSpaceEx(a, len, PAGE_READWRITE | PAGE_NOCACHE);
}

static ULONG Rd32(PUCHAR b, ULONG off)
{
    return READ_REGISTER_ULONG((volatile ULONG *)(b + off));
}

static VOID Wr32(PUCHAR b, ULONG off, ULONG val)
{
    WRITE_REGISTER_ULONG((volatile ULONG *)(b + off), val);
}

static VOID SetBits(PUCHAR b, ULONG off, ULONG bits)
{
    Wr32(b, off, Rd32(b, off) | bits);
    KeStallExecutionProcessor(10);
}

static VOID Unload(PDRIVER_OBJECT drv)
{
    UNREFERENCED_PARAMETER(drv);
}

NTSTATUS DriverEntry(PDRIVER_OBJECT drv, PUNICODE_STRING regPath)
{
    PUCHAR gcc71, gcc52, gpucc, smmu;
    ULONG t, gdscr0, c0, f0, b0;

    UNREFERENCED_PARAMETER(regPath);
    drv->DriverUnload = Unload;

    gcc71 = MapIo(0x00171000ull, 0x1000);
    gcc52 = MapIo(0x00152000ull, 0x1000);
    gpucc = MapIo(0x03D90000ull, 0x9000);
    smmu  = MapIo(0x03DA0000ull, 0x1000);

    if (!gcc71 || !gcc52 || !gpucc || !smmu) {
        LOG("MmMapIoSpaceEx failed (gcc71=%p gcc52=%p gpucc=%p smmu=%p)", gcc71, gcc52, gpucc, smmu);
        if (gcc71) MmUnmapIoSpace(gcc71, 0x1000);
        if (gcc52) MmUnmapIoSpace(gcc52, 0x1000);
        if (gpucc) MmUnmapIoSpace(gpucc, 0x9000);
        if (smmu)  MmUnmapIoSpace(smmu, 0x1000);
        return STATUS_SUCCESS;
    }

    /* 1. GCC GPU clocks & GPLL0 votes (offsets from Linux gcc-sm8250.c) */
    SetBits(gcc71, 0x004, 1u);                       /* gcc_gpu_cfg_ahb_clk */
    SetBits(gcc52, 0x000, (1u << 15) | (1u << 16));  /* gcc_gpu_gpll0(_div)_clk_src votes */
    SetBits(gcc71, 0x00C, 1u);                       /* gcc_gpu_memnoc_gfx_clk */
    SetBits(gcc71, 0x018, 1u);                       /* gcc_gpu_snoc_dvm_gfx_clk */

    /* 2. GPUCC AHB/CXO + CX GDSC on (offsets from Linux gpucc-sm8250.c) */
    SetBits(gpucc, 0x1078, 1u);                      /* gpu_cc_ahb_clk */
    SetBits(gpucc, 0x109C, 1u);                      /* gpu_cc_cxo_clk */

    gdscr0 = Rd32(gpucc, 0x106C);
    Wr32(gpucc, 0x106C, gdscr0 & ~1u);               /* clear SW_COLLAPSE */
    for (t = 0; t < 1000 && !(Rd32(gpucc, 0x1540) & 0x80000000u); t++) {
        KeStallExecutionProcessor(10);
    }

    /* 3. HLOS GPU SMMU clock vote + remaining CX branches */
    SetBits(gpucc, 0x5000, 1u);                      /* gpu_cc_hlos1_vote_gpu_smmu_clk */
    SetBits(gpucc, 0x107C, 1u);                      /* gpu_cc_crc_ahb_clk */
    SetBits(gpucc, 0x1088, 1u);                      /* gpu_cc_cx_apb_clk */
    SetBits(gpucc, 0x108C, 1u);                      /* gpu_cc_cx_snoc_dvm_clk */
    SetBits(gpucc, 0x1004, 1u);                      /* gpu_cc_cxo_aon_clk */

    /* 4. GMU clock: 200 MHz from GPLL0_OUT_MAIN_DIV (src 6, div 1.5 -> field 2) */
    c0 = Rd32(gpucc, 0x1120);
    f0 = Rd32(gpucc, 0x1124);
    b0 = Rd32(gpucc, 0x1098);
    Wr32(gpucc, 0x1124, (f0 & ~0x71Fu) | (6u << 8) | 2u);
    Wr32(gpucc, 0x1120, Rd32(gpucc, 0x1120) | 1u);   /* CMD_RCGR UPDATE */
    for (t = 0; t < 500 && (Rd32(gpucc, 0x1120) & 1u); t++) {
        KeStallExecutionProcessor(1);
    }
    SetBits(gpucc, 0x1098, 1u);                      /* gpu_cc_cx_gmu_clk */
    for (t = 0; t < 500 && (Rd32(gpucc, 0x1098) & 0x80000000u); t++) {
        KeStallExecutionProcessor(1);
    }

    /* 5. DDRSS GPU AXI clock (safe read-only SMMU ID check; never touch 0x3DA6000) */
    SetBits(gcc71, 0x154, 1u);                       /* gcc_ddrss_gpu_axi_clk */

    LOG("CX ready: gdscr %08X->%08X hw_ctrl=%08X gmu_clk=%08X->%08X/%08X->%08X cx_gmu=%08X->%08X smmu sCR0=%08X IDR0=%08X",
        gdscr0, Rd32(gpucc, 0x106C), Rd32(gpucc, 0x1540),
        c0, Rd32(gpucc, 0x1120), f0, Rd32(gpucc, 0x1124),
        b0, Rd32(gpucc, 0x1098), Rd32(smmu, 0x00), Rd32(smmu, 0x20));

    MmUnmapIoSpace(gcc71, 0x1000);
    MmUnmapIoSpace(gcc52, 0x1000);
    MmUnmapIoSpace(gpucc, 0x9000);
    MmUnmapIoSpace(smmu, 0x1000);
    return STATUS_SUCCESS;
}
