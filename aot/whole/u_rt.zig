//! Stratum 6b: Lazily-Emitted Freestanding Runtime Helpers (Zero Libc, Zero Tracing GC).
//!
//! Zero horizontal imports within Stratum 6 (imports only Strata 0..4).
//! Emits only the runtime pieces that emitted code references (`isLabelReferenced`):
//!   1. Memory management: non-moving 64 KiB chunked arena (`arena_alloc`), tracked standalone
//!      `mmap` list (`dyn_mmap` / `dyn_munmap`), guaranteed `cleanup_all` + `exit_ok`, checked
//!      dynamic `all_results` buffer (`ensure_all_res`).
//!   2. Print & `arg`: wrappers around Phase 1 `cli_print_rt` saving/restoring `rbp/r13/r14/r15`
//!      into `RuntimeCtx` so hot loops keep all 4 callee-saved GPRs free; lazy `arg[i]` reader.
//!   3. Strings & conversions: `str_eq`, `str_cmp`, `builtin_type`, and `builtin_tonumber`
//!      (via Phase 1 `cli_number_parse`). No helper creates a string except `arg_get`.
//!   4. Numeric & math: G6/G7 128-entry double-double `pow_f64` + `integer_power` + `vsqrtsd`
//!      fast path, `fmod_f64` (via Phase 1 `cli_arith_mod`), `floordiv_f64`, `poly_arith` and
//!      `poly_cmp`.
//!   5. Unified self-describing containers (`tbl_new`, `tbl_get`, `tbl_set`, `tbl_len`,
//!      `tbl_promote_dyn`) covering all 6 `TableKind`s + G4 backward-shift hash table +
//!      incremental O(1) `BorderInfo` `bin[32]`.

const std = @import("std");
const cfg = @import("u_cfg.zig");
const layout = @import("u_layout.zig");
const cache = @import("u_cache.zig");
const avx2 = @import("u_avx2.zig");

const CheckedAsm = cache.CheckedAsm;
const Reg = cache.Reg;
const Label = cache.Label;
const RtLabels = cache.RtLabels;
const Ctx = layout.Ctx;
const Tbl = layout.Tbl;
const StrObj = layout.StrObj;

// ---------------------------------------------------------------------------
// Exact Zig 0.17 compiler_rt/log.zig 128-entry table (32 B/entry, 4 KiB total)
// Bit-identical to `src/fmath.zig` (`std.math.pow` / `@log` / `@exp`), 0 ULP diff.
// ---------------------------------------------------------------------------

const ZigLogEntry = struct { invc: f64, logc: f64, chi: f64, clo: f64 };

const zig_log_tab: [128]ZigLogEntry = .{
    .{ .invc = 0x1.734f0c3e0de9fp+0, .logc = -0x1.7cc7f79e69000p-2, .chi = 0x1.61000014fb66bp-1, .clo = 0x1.e026c91425b3cp-56 },
    .{ .invc = 0x1.713786a2ce91fp+0, .logc = -0x1.76feec20d0000p-2, .chi = 0x1.63000034db495p-1, .clo = 0x1.dbfea48005d41p-55 },
    .{ .invc = 0x1.6f26008fab5a0p+0, .logc = -0x1.713e31351e000p-2, .chi = 0x1.650000d94d478p-1, .clo = 0x1.e7fa786d6a5b7p-55 },
    .{ .invc = 0x1.6d1a61f138c7dp+0, .logc = -0x1.6b85b38287800p-2, .chi = 0x1.67000074e6fadp-1, .clo = 0x1.1fcea6b54254cp-57 },
    .{ .invc = 0x1.6b1490bc5b4d1p+0, .logc = -0x1.65d5590807800p-2, .chi = 0x1.68ffffedf0faep-1, .clo = -0x1.c7e274c590efdp-56 },
    .{ .invc = 0x1.69147332f0cbap+0, .logc = -0x1.602d076180000p-2, .chi = 0x1.6b0000763c5bcp-1, .clo = -0x1.ac16848dcda01p-55 },
    .{ .invc = 0x1.6719f18224223p+0, .logc = -0x1.5a8ca86909000p-2, .chi = 0x1.6d0001e5cc1f6p-1, .clo = 0x1.33f1c9d499311p-55 },
    .{ .invc = 0x1.6524f99a51ed9p+0, .logc = -0x1.54f4356035000p-2, .chi = 0x1.6efffeb05f63ep-1, .clo = -0x1.e80041ae22d53p-56 },
    .{ .invc = 0x1.63356aa8f24c4p+0, .logc = -0x1.4f637c36b4000p-2, .chi = 0x1.710000e86978p-1, .clo = 0x1.bff6671097952p-56 },
    .{ .invc = 0x1.614b36b9ddc14p+0, .logc = -0x1.49da7fda85000p-2, .chi = 0x1.72ffffc67e912p-1, .clo = 0x1.c00e226bd8724p-55 },
    .{ .invc = 0x1.5f66452c65c4cp+0, .logc = -0x1.445923989a800p-2, .chi = 0x1.74fffdf81116ap-1, .clo = -0x1.e02916ef101d2p-57 },
    .{ .invc = 0x1.5d867b5912c4fp+0, .logc = -0x1.3edf439b0b800p-2, .chi = 0x1.770000f679c9p-1, .clo = -0x1.7fc71cd549c74p-57 },
    .{ .invc = 0x1.5babccb5b90dep+0, .logc = -0x1.396ce448f7000p-2, .chi = 0x1.78ffffa7ec835p-1, .clo = 0x1.1bec19ef50483p-55 },
    .{ .invc = 0x1.59d61f2d91a78p+0, .logc = -0x1.3401e17bda000p-2, .chi = 0x1.7affffe20c2e6p-1, .clo = -0x1.07e1729cc6465p-56 },
    .{ .invc = 0x1.5805612465687p+0, .logc = -0x1.2e9e2ef468000p-2, .chi = 0x1.7cfffed3fc9p-1, .clo = -0x1.08072087b8b1cp-55 },
    .{ .invc = 0x1.56397cee76bd3p+0, .logc = -0x1.2941b3830e000p-2, .chi = 0x1.7efffe9261a76p-1, .clo = 0x1.dc0286d9df9aep-55 },
    .{ .invc = 0x1.54725e2a77f93p+0, .logc = -0x1.23ec58cda8800p-2, .chi = 0x1.81000049ca3e8p-1, .clo = 0x1.97fd251e54c33p-55 },
    .{ .invc = 0x1.52aff42064583p+0, .logc = -0x1.1e9e129279000p-2, .chi = 0x1.8300017932c8fp-1, .clo = -0x1.afee9b630f381p-55 },
    .{ .invc = 0x1.50f22dbb2bddfp+0, .logc = -0x1.1956d2b48f800p-2, .chi = 0x1.850000633739cp-1, .clo = 0x1.9bfbf6b6535bcp-55 },
    .{ .invc = 0x1.4f38f4734ded7p+0, .logc = -0x1.141679ab9f800p-2, .chi = 0x1.87000204289c6p-1, .clo = -0x1.bbf65f3117b75p-55 },
    .{ .invc = 0x1.4d843cfde2840p+0, .logc = -0x1.0edd094ef9800p-2, .chi = 0x1.88fffebf57904p-1, .clo = -0x1.9006ea23dcb57p-55 },
    .{ .invc = 0x1.4bd3ec078a3c8p+0, .logc = -0x1.09aa518db1000p-2, .chi = 0x1.8b00022bc04dfp-1, .clo = -0x1.d00df38e04b0ap-56 },
    .{ .invc = 0x1.4a27fc3e0258ap+0, .logc = -0x1.047e65263b800p-2, .chi = 0x1.8cfffe50c1b8ap-1, .clo = -0x1.8007146ff9f05p-55 },
    .{ .invc = 0x1.4880524d48434p+0, .logc = -0x1.feb224586f000p-3, .chi = 0x1.8effffc918e43p-1, .clo = 0x1.3817bd07a7038p-55 },
    .{ .invc = 0x1.46dce1b192d0bp+0, .logc = -0x1.f474a7517b000p-3, .chi = 0x1.910001efa5fc7p-1, .clo = 0x1.93e9176dfb403p-55 },
    .{ .invc = 0x1.453d9d3391854p+0, .logc = -0x1.ea4443d103000p-3, .chi = 0x1.9300013467bb9p-1, .clo = 0x1.f804e4b980276p-56 },
    .{ .invc = 0x1.43a2744b4845ap+0, .logc = -0x1.e020d44e9b000p-3, .chi = 0x1.94fffe6ee076fp-1, .clo = -0x1.f7ef0d9ff622ep-55 },
    .{ .invc = 0x1.420b54115f8fbp+0, .logc = -0x1.d60a22977f000p-3, .chi = 0x1.96fffde3c12d1p-1, .clo = -0x1.082aa962638bap-56 },
    .{ .invc = 0x1.40782da3ef4b1p+0, .logc = -0x1.cc00104959000p-3, .chi = 0x1.98ffff4458a0dp-1, .clo = -0x1.7801b9164a8efp-55 },
    .{ .invc = 0x1.3ee8f5d57fe8fp+0, .logc = -0x1.c202956891000p-3, .chi = 0x1.9afffdd982e3ep-1, .clo = -0x1.740e08a5a9337p-55 },
    .{ .invc = 0x1.3d5d9a00b4ce9p+0, .logc = -0x1.b81178d811000p-3, .chi = 0x1.9cfffed49fb66p-1, .clo = 0x1.fce08c19bep-60 },
    .{ .invc = 0x1.3bd60c010c12bp+0, .logc = -0x1.ae2c9ccd3d000p-3, .chi = 0x1.9f00020f19c51p-1, .clo = -0x1.a3faa27885b0ap-55 },
    .{ .invc = 0x1.3a5242b75dab8p+0, .logc = -0x1.a45402e129000p-3, .chi = 0x1.a10001145b006p-1, .clo = 0x1.4ff489958da56p-56 },
    .{ .invc = 0x1.38d22cd9fd002p+0, .logc = -0x1.9a877681df000p-3, .chi = 0x1.a300007bbf6fap-1, .clo = 0x1.cbeab8a2b6d18p-55 },
    .{ .invc = 0x1.3755bc5847a1cp+0, .logc = -0x1.90c6d69483000p-3, .chi = 0x1.a500010971d79p-1, .clo = 0x1.8fecadd78793p-55 },
    .{ .invc = 0x1.35dce49ad36e2p+0, .logc = -0x1.87120a645c000p-3, .chi = 0x1.a70001df52e48p-1, .clo = -0x1.f41763dd8abdbp-55 },
    .{ .invc = 0x1.34679984dd440p+0, .logc = -0x1.7d68fb4143000p-3, .chi = 0x1.a90001c593352p-1, .clo = -0x1.ebf0284c27612p-55 },
    .{ .invc = 0x1.32f5cceffcb24p+0, .logc = -0x1.73cb83c627000p-3, .chi = 0x1.ab0002a4f3e4bp-1, .clo = -0x1.9fd043cff3f5fp-57 },
    .{ .invc = 0x1.3187775a10d49p+0, .logc = -0x1.6a39a9b376000p-3, .chi = 0x1.acfffd7ae1ed1p-1, .clo = -0x1.23ee7129070b4p-55 },
    .{ .invc = 0x1.301c8373e3990p+0, .logc = -0x1.60b3154b7a000p-3, .chi = 0x1.aefffee510478p-1, .clo = 0x1.a063ee00edea3p-57 },
    .{ .invc = 0x1.2eb4ebb95f841p+0, .logc = -0x1.5737d76243000p-3, .chi = 0x1.b0fffdb650d5bp-1, .clo = 0x1.a06c8381f0ab9p-58 },
    .{ .invc = 0x1.2d50a0219a9d1p+0, .logc = -0x1.4dc7b8fc23000p-3, .chi = 0x1.b2ffffeaaca57p-1, .clo = -0x1.9011e74233c1dp-56 },
    .{ .invc = 0x1.2bef9a8b7fd2ap+0, .logc = -0x1.4462c51d20000p-3, .chi = 0x1.b4fffd995badcp-1, .clo = -0x1.9ff1068862a9fp-56 },
    .{ .invc = 0x1.2a91c7a0c1babp+0, .logc = -0x1.3b08abc830000p-3, .chi = 0x1.b7000249e659cp-1, .clo = 0x1.aff45d0864f3ep-55 },
    .{ .invc = 0x1.293726014b530p+0, .logc = -0x1.31b996b490000p-3, .chi = 0x1.b8ffff987164p-1, .clo = 0x1.cfe7796c2c3f9p-56 },
    .{ .invc = 0x1.27dfa5757a1f5p+0, .logc = -0x1.2875490a44000p-3, .chi = 0x1.bafffd204cb4fp-1, .clo = -0x1.3ff27eef22bc4p-57 },
    .{ .invc = 0x1.268b39b1d3bbfp+0, .logc = -0x1.1f3b9f879a000p-3, .chi = 0x1.bcfffd2415c45p-1, .clo = -0x1.cffb7ee3bea21p-57 },
    .{ .invc = 0x1.2539d838ff5bdp+0, .logc = -0x1.160c8252ca000p-3, .chi = 0x1.beffff86309dfp-1, .clo = -0x1.14103972e0b5cp-55 },
    .{ .invc = 0x1.23eb7aac9083bp+0, .logc = -0x1.0ce7f57f72000p-3, .chi = 0x1.c0fffe1b57653p-1, .clo = 0x1.bc16494b76a19p-55 },
    .{ .invc = 0x1.22a012ba940b6p+0, .logc = -0x1.03cdc49fea000p-3, .chi = 0x1.c2ffff1fa57e3p-1, .clo = -0x1.4feef8d30c6edp-57 },
    .{ .invc = 0x1.2157996cc4132p+0, .logc = -0x1.f57bdbc4b8000p-4, .chi = 0x1.c4fffdcbfe424p-1, .clo = -0x1.43f68bcec4775p-55 },
    .{ .invc = 0x1.201201dd2fc9bp+0, .logc = -0x1.e370896404000p-4, .chi = 0x1.c6fffed54b9f7p-1, .clo = 0x1.47ea3f053e0ecp-55 },
    .{ .invc = 0x1.1ecf4494d480bp+0, .logc = -0x1.d17983ef94000p-4, .chi = 0x1.c8fffeb998fd5p-1, .clo = 0x1.383068df992f1p-56 },
    .{ .invc = 0x1.1d8f5528f6569p+0, .logc = -0x1.bf9674ed8a000p-4, .chi = 0x1.cb0002125219ap-1, .clo = -0x1.8fd8e64180e04p-57 },
    .{ .invc = 0x1.1c52311577e7cp+0, .logc = -0x1.adc79202f6000p-4, .chi = 0x1.ccfffdd94469cp-1, .clo = 0x1.e7ebe1cc7ea72p-55 },
    .{ .invc = 0x1.1b17c74cb26e9p+0, .logc = -0x1.9c0c3e7288000p-4, .chi = 0x1.cefffeafdc476p-1, .clo = 0x1.ebe39ad9f88fep-55 },
    .{ .invc = 0x1.19e010c2c1ab6p+0, .logc = -0x1.8a646b372c000p-4, .chi = 0x1.d1000169af82bp-1, .clo = 0x1.57d91a8b95a71p-56 },
    .{ .invc = 0x1.18ab07bb670bdp+0, .logc = -0x1.78d01b3ac0000p-4, .chi = 0x1.d30000d0ff71dp-1, .clo = 0x1.9c1906970c7dap-55 },
    .{ .invc = 0x1.1778a25efbcb6p+0, .logc = -0x1.674f145380000p-4, .chi = 0x1.d4fffea790fc4p-1, .clo = -0x1.80e37c558fe0cp-58 },
    .{ .invc = 0x1.1648d354c31dap+0, .logc = -0x1.55e0e6d878000p-4, .chi = 0x1.d70002edc87e5p-1, .clo = -0x1.f80d64dc10f44p-56 },
    .{ .invc = 0x1.151b990275fddp+0, .logc = -0x1.4485cdea1e000p-4, .chi = 0x1.d900021dc82aap-1, .clo = -0x1.47c8f94fd5c5cp-56 },
    .{ .invc = 0x1.13f0ea432d24cp+0, .logc = -0x1.333d94d6aa000p-4, .chi = 0x1.dafffd86b0283p-1, .clo = 0x1.c7f1dc521617ep-55 },
    .{ .invc = 0x1.12c8b7210f9dap+0, .logc = -0x1.22079f8c56000p-4, .chi = 0x1.dd000296c4739p-1, .clo = 0x1.8019eb2ffb153p-55 },
    .{ .invc = 0x1.11a3028ecb531p+0, .logc = -0x1.10e4698622000p-4, .chi = 0x1.defffe54490f5p-1, .clo = 0x1.e00d2c652cc89p-57 },
    .{ .invc = 0x1.107fbda8434afp+0, .logc = -0x1.ffa6c6ad20000p-5, .chi = 0x1.e0fffcdabf694p-1, .clo = -0x1.f8340202d69d2p-56 },
    .{ .invc = 0x1.0f5ee0f4e6bb3p+0, .logc = -0x1.dda8d4a774000p-5, .chi = 0x1.e2fffdb52c8ddp-1, .clo = 0x1.b00c1ca1b0864p-56 },
    .{ .invc = 0x1.0e4065d2a9fcep+0, .logc = -0x1.bbcece4850000p-5, .chi = 0x1.e4ffff24216efp-1, .clo = 0x1.2ffa8b094ab51p-56 },
    .{ .invc = 0x1.0d244632ca521p+0, .logc = -0x1.9a1894012c000p-5, .chi = 0x1.e6fffe88a5e11p-1, .clo = -0x1.7f673b1efbe59p-58 },
    .{ .invc = 0x1.0c0a77ce2981ap+0, .logc = -0x1.788583302c000p-5, .chi = 0x1.e9000119eff0dp-1, .clo = -0x1.4808d5e0bc801p-55 },
    .{ .invc = 0x1.0af2f83c636d1p+0, .logc = -0x1.5715e67d68000p-5, .chi = 0x1.eafffdfa51744p-1, .clo = 0x1.80006d54320b5p-56 },
    .{ .invc = 0x1.09ddb98a01339p+0, .logc = -0x1.35c8a49658000p-5, .chi = 0x1.ed0001a127fa1p-1, .clo = -0x1.002f860565c92p-58 },
    .{ .invc = 0x1.08cabaf52e7dfp+0, .logc = -0x1.149e364154000p-5, .chi = 0x1.ef00007babcc4p-1, .clo = -0x1.540445d35e611p-55 },
    .{ .invc = 0x1.07b9f2f4e28fbp+0, .logc = -0x1.e72c082eb8000p-6, .chi = 0x1.f0ffff57a8d02p-1, .clo = -0x1.ffb3139ef9105p-59 },
    .{ .invc = 0x1.06ab58c358f19p+0, .logc = -0x1.a55f152528000p-6, .chi = 0x1.f30001ee58ac7p-1, .clo = 0x1.a81acf2731155p-55 },
    .{ .invc = 0x1.059eea5ecf92cp+0, .logc = -0x1.63d62cf818000p-6, .chi = 0x1.f4ffff5823494p-1, .clo = 0x1.a3f41d4d7c743p-55 },
    .{ .invc = 0x1.04949cdd12c90p+0, .logc = -0x1.228fb8caa0000p-6, .chi = 0x1.f6ffffca94c6bp-1, .clo = -0x1.202f41c987875p-57 },
    .{ .invc = 0x1.038c6c6f0ada9p+0, .logc = -0x1.c317b20f90000p-7, .chi = 0x1.f8fffe1f9c441p-1, .clo = 0x1.77dd1f477e74bp-56 },
    .{ .invc = 0x1.02865137932a9p+0, .logc = -0x1.419355daa0000p-7, .chi = 0x1.fafffd2e0e37ep-1, .clo = -0x1.f01199a7ca331p-57 },
    .{ .invc = 0x1.0182427ea7348p+0, .logc = -0x1.81203c2ec0000p-8, .chi = 0x1.fd0001c77e49ep-1, .clo = 0x1.181ee4bceacb1p-56 },
    .{ .invc = 0x1.008040614b195p+0, .logc = -0x1.0040979240000p-9, .chi = 0x1.feffff7e0c331p-1, .clo = -0x1.e05370170875ap-57 },
    .{ .invc = 0x1.fe01ff726fa1ap-1, .logc = 0x1.feff384900000p-9, .chi = 0x1.00ffff465606ep+0, .clo = -0x1.a7ead491c0adap-55 },
    .{ .invc = 0x1.fa11cc261ea74p-1, .logc = 0x1.7dc41353d0000p-7, .chi = 0x1.02ffff3867a58p+0, .clo = -0x1.77f69c3fcb2ep-54 },
    .{ .invc = 0x1.f6310b081992ep-1, .logc = 0x1.3cea3c4c28000p-6, .chi = 0x1.04ffffdfc0d17p+0, .clo = 0x1.7bffe34cb945bp-54 },
    .{ .invc = 0x1.f25f63ceeadcdp-1, .logc = 0x1.b9fc114890000p-6, .chi = 0x1.0700003cd4d82p+0, .clo = 0x1.20083c0e456cbp-55 },
    .{ .invc = 0x1.ee9c8039113e7p-1, .logc = 0x1.1b0d8ce110000p-5, .chi = 0x1.08ffff9f2cbe8p+0, .clo = -0x1.dffdfbe37751ap-57 },
    .{ .invc = 0x1.eae8078cbb1abp-1, .logc = 0x1.58a5bd001c000p-5, .chi = 0x1.0b000010cda65p+0, .clo = -0x1.13f7faee626ebp-54 },
    .{ .invc = 0x1.e741aa29d0c9bp-1, .logc = 0x1.95c8340d88000p-5, .chi = 0x1.0d00001a4d338p+0, .clo = 0x1.07dfa79489ff7p-55 },
    .{ .invc = 0x1.e3a91830a99b5p-1, .logc = 0x1.d276aef578000p-5, .chi = 0x1.0effffadafdfdp+0, .clo = -0x1.7040570d66bcp-56 },
    .{ .invc = 0x1.e01e009609a56p-1, .logc = 0x1.07598e598c000p-4, .chi = 0x1.110000bbafd96p+0, .clo = 0x1.e80d4846d0b62p-55 },
    .{ .invc = 0x1.dca01e577bb98p-1, .logc = 0x1.253f5e30d2000p-4, .chi = 0x1.12ffffae5f45dp+0, .clo = 0x1.dbffa64fd36efp-54 },
    .{ .invc = 0x1.d92f20b7c9103p-1, .logc = 0x1.42edd8b380000p-4, .chi = 0x1.150000dd59ad9p+0, .clo = 0x1.a0077701250aep-54 },
    .{ .invc = 0x1.d5cac66fb5ccep-1, .logc = 0x1.606598757c000p-4, .chi = 0x1.170000f21559ap+0, .clo = 0x1.dfdf9e2e3deeep-55 },
    .{ .invc = 0x1.d272caa5ede9dp-1, .logc = 0x1.7da76356a0000p-4, .chi = 0x1.18ffffc275426p+0, .clo = 0x1.10030dc3b7273p-54 },
    .{ .invc = 0x1.cf26e3e6b2ccdp-1, .logc = 0x1.9ab434e1c6000p-4, .chi = 0x1.1b000123d3c59p+0, .clo = 0x1.97f7980030188p-54 },
    .{ .invc = 0x1.cbe6da2a77902p-1, .logc = 0x1.b78c7bb0d6000p-4, .chi = 0x1.1cffff8299eb7p+0, .clo = -0x1.5f932ab9f8c67p-57 },
    .{ .invc = 0x1.c8b266d37086dp-1, .logc = 0x1.d431332e72000p-4, .chi = 0x1.1effff48ad4p+0, .clo = 0x1.37fbf9da75bebp-54 },
    .{ .invc = 0x1.c5894bd5d5804p-1, .logc = 0x1.f0a3171de6000p-4, .chi = 0x1.210000c8b86a4p+0, .clo = 0x1.f806b91fd5b22p-54 },
    .{ .invc = 0x1.c26b533bb9f8cp-1, .logc = 0x1.067152b914000p-3, .chi = 0x1.2300003854303p+0, .clo = 0x1.3ffc2eb9fbf33p-54 },
    .{ .invc = 0x1.bf583eeece73fp-1, .logc = 0x1.147858292b000p-3, .chi = 0x1.24fffffbcf684p+0, .clo = 0x1.601e77e2e2e72p-56 },
    .{ .invc = 0x1.bc4fd75db96c1p-1, .logc = 0x1.2266ecdca3000p-3, .chi = 0x1.26ffff52921d9p+0, .clo = 0x1.ffcbb767f0c61p-56 },
    .{ .invc = 0x1.b951e0c864a28p-1, .logc = 0x1.303d7a6c55000p-3, .chi = 0x1.2900014933a3cp+0, .clo = -0x1.202ca3c02412bp-56 },
    .{ .invc = 0x1.b65e2c5ef3e2cp-1, .logc = 0x1.3dfc33c331000p-3, .chi = 0x1.2b00014556313p+0, .clo = -0x1.2808233f21f02p-54 },
    .{ .invc = 0x1.b374867c9888bp-1, .logc = 0x1.4ba366b7a8000p-3, .chi = 0x1.2cfffebfe523bp+0, .clo = -0x1.8ff7e384fdcf2p-55 },
    .{ .invc = 0x1.b094b211d304ap-1, .logc = 0x1.5933928d1f000p-3, .chi = 0x1.2f0000bb8ad96p+0, .clo = -0x1.5ff51503041c5p-55 },
    .{ .invc = 0x1.adbe885f2ef7ep-1, .logc = 0x1.66acd2418f000p-3, .chi = 0x1.30ffffb7ae2afp+0, .clo = -0x1.10071885e289dp-55 },
    .{ .invc = 0x1.aaf1d31603da2p-1, .logc = 0x1.740f8ec669000p-3, .chi = 0x1.32ffffeac5f7fp+0, .clo = -0x1.1ff5d3fb7b715p-54 },
    .{ .invc = 0x1.a82e63fd358a7p-1, .logc = 0x1.815c0f51af000p-3, .chi = 0x1.350000ca66756p+0, .clo = 0x1.57f82228b82bdp-54 },
    .{ .invc = 0x1.a5740ef09738bp-1, .logc = 0x1.8e92954f68000p-3, .chi = 0x1.3700011fbf721p+0, .clo = 0x1.000bac40dd5ccp-55 },
    .{ .invc = 0x1.a2c2a90ab4b27p-1, .logc = 0x1.9bb3602f84000p-3, .chi = 0x1.38ffff9592fb9p+0, .clo = -0x1.43f9d2db2a751p-54 },
    .{ .invc = 0x1.a01a01393f2d1p-1, .logc = 0x1.a8bed1c2c0000p-3, .chi = 0x1.3b00004ddd242p+0, .clo = 0x1.57f6b707638e1p-55 },
    .{ .invc = 0x1.9d79f24db3c1bp-1, .logc = 0x1.b5b515c01d000p-3, .chi = 0x1.3cffff5b2c957p+0, .clo = 0x1.a023a10bf1231p-56 },
    .{ .invc = 0x1.9ae2505c7b190p-1, .logc = 0x1.c2967ccbcc000p-3, .chi = 0x1.3efffeab0b418p+0, .clo = 0x1.87f6d66b152bp-54 },
    .{ .invc = 0x1.9852ef297ce2fp-1, .logc = 0x1.cf635d5486000p-3, .chi = 0x1.410001532aff4p+0, .clo = 0x1.7f8375f198524p-57 },
    .{ .invc = 0x1.95cbaeea44b75p-1, .logc = 0x1.dc1bd3446c000p-3, .chi = 0x1.4300017478b29p+0, .clo = 0x1.301e672dc5143p-55 },
    .{ .invc = 0x1.934c69de74838p-1, .logc = 0x1.e8c01b8cfe000p-3, .chi = 0x1.44fffe795b463p+0, .clo = 0x1.9ff69b8b2895ap-55 },
    .{ .invc = 0x1.90d4f2f6752e6p-1, .logc = 0x1.f5509c0179000p-3, .chi = 0x1.46fffe80475ep+0, .clo = -0x1.5c0b19bc2f254p-54 },
    .{ .invc = 0x1.8e6528effd79dp-1, .logc = 0x1.00e6c121fb800p-2, .chi = 0x1.48fffef6fc1e7p+0, .clo = 0x1.b4009f23a2a72p-54 },
    .{ .invc = 0x1.8bfce9fcc007cp-1, .logc = 0x1.071b80e93d000p-2, .chi = 0x1.4afffe5bea704p+0, .clo = -0x1.4ffb7bf0d7d45p-54 },
    .{ .invc = 0x1.899c0dabec30ep-1, .logc = 0x1.0d46b9e867000p-2, .chi = 0x1.4d000171027dep+0, .clo = -0x1.9c06471dc6a3dp-54 },
    .{ .invc = 0x1.87427aa2317fbp-1, .logc = 0x1.13687334bd000p-2, .chi = 0x1.4f0000ff03ee2p+0, .clo = 0x1.77f890b85531cp-54 },
    .{ .invc = 0x1.84f00acb39a08p-1, .logc = 0x1.1980d67234800p-2, .chi = 0x1.5100012dc4bd1p+0, .clo = 0x1.004657166a436p-57 },
    .{ .invc = 0x1.82a49e8653e55p-1, .logc = 0x1.1f8ffe0cc8000p-2, .chi = 0x1.530001605277ap+0, .clo = -0x1.6bfcece233209p-54 },
    .{ .invc = 0x1.8060195f40260p-1, .logc = 0x1.2595fd7636800p-2, .chi = 0x1.54fffecdb704cp+0, .clo = -0x1.902720505a1d7p-55 },
    .{ .invc = 0x1.7e22563e0a329p-1, .logc = 0x1.2b9300914a800p-2, .chi = 0x1.56fffef5f54a9p+0, .clo = 0x1.bbfe60ec96412p-54 },
    .{ .invc = 0x1.7beb377dcb5adp-1, .logc = 0x1.3187210436000p-2, .chi = 0x1.5900017e61012p+0, .clo = 0x1.87ec581afef9p-55 },
    .{ .invc = 0x1.79baa679725c2p-1, .logc = 0x1.377266dec1800p-2, .chi = 0x1.5b00003c93e92p+0, .clo = -0x1.f41080abf0ccp-54 },
    .{ .invc = 0x1.77907f2170657p-1, .logc = 0x1.3d54ffbaf3000p-2, .chi = 0x1.5d0001d4919bcp+0, .clo = -0x1.8812afb254729p-54 },
    .{ .invc = 0x1.756cadbd6130cp-1, .logc = 0x1.432eee32fe000p-2, .chi = 0x1.5efffe7b87a89p+0, .clo = -0x1.47eb780ed6904p-54 },
};
// ---------------------------------------------------------------------------
// 1. Memory Management (`cleanup_all`, `exit_ok`, `arena_alloc`, `dyn_mmap`, `dyn_munmap`, `ensure_all_res`)
// ---------------------------------------------------------------------------

fn emitExitOk(a: *CheckedAsm, rtl: *const RtLabels) !void {
    // `exit_ok()`: flushes buffered stdout (when print is used), frees all mappings, sys_exit(0)
    try a.bindRawLabel(rtl.exit_ok);
    const has_print = a.isLabelReferenced(rtl.print_val) or
        a.isLabelReferenced(rtl.print_tab) or
        a.isLabelReferenced(rtl.print_nl) or
        a.isLabelReferenced(rtl.builtin_print) or
        a.isLabelReferenced(rtl.print_flush);
    if (has_print) {
        const skip_flush = try a.label();
        try a.movRegMem(.rax, .r12, Ctx.PRINT_CUR);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, skip_flush);
        try a.cmpRegReg(.rax, .r12);
        try a.jcc(.be, skip_flush);
        try a.callLabel(rtl.print_flush);
        try a.bindRawLabel(skip_flush);
    }
    try a.callLabel(rtl.cleanup_all);
    try a.movRegImm32(.rax, 60); // sys_exit
    try a.xorRegReg(.rdi, .rdi);
    try a.syscall();
}

fn emitMemoryHelpers(a: *CheckedAsm, rtl: *const RtLabels) !void {
    const need_prep_all_res = a.isLabelReferenced(rtl.prep_all_res_args);
    const need_ensure_all_res = a.isLabelReferenced(rtl.ensure_all_res) or need_prep_all_res;
    const need_buf_free = a.isLabelReferenced(rtl.buf_free);
    const need_buf_alloc = a.isLabelReferenced(rtl.buf_alloc);
    const need_dyn_mremap = a.isLabelReferenced(rtl.dyn_mremap);
    const need_dyn_mmap = a.isLabelReferenced(rtl.dyn_mmap) or need_buf_alloc or need_ensure_all_res;
    const need_dyn_munmap = a.isLabelReferenced(rtl.dyn_munmap) or need_buf_free;
    const need_arena_alloc = a.isLabelReferenced(rtl.arena_alloc) or need_buf_alloc or need_ensure_all_res or need_dyn_mmap;
    const need_oom = need_arena_alloc or need_dyn_mmap or need_dyn_mremap;

    // `cleanup_all()`: deterministically unmaps every tracked DynNode & arena chunk
    try a.bindRawLabel(rtl.cleanup_all);
    try a.push(.rbx);
    try a.push(.r13);

    // Walk DYN_LIST
    const dyn_loop = try a.label();
    const dyn_done = try a.label();
    const dyn_skip = try a.label();
    try a.movRegMem(.rbx, .r12, Ctx.DYN_LIST);
    try a.bindRawLabel(dyn_loop);
    try a.testRegReg(.rbx, .rbx);
    try a.jcc(.e, dyn_done);
    try a.movRegMem(.r13, .rbx, layout.DynNode.NEXT);
    try a.movRegMem(.rdi, .rbx, layout.DynNode.PTR);
    try a.testRegReg(.rdi, .rdi);
    try a.jcc(.e, dyn_skip);
    try a.movRegMem(.rsi, .rbx, layout.DynNode.SIZE);
    try a.movRegImm32(.rax, 11); // sys_munmap
    try a.syscall();
    try a.bindRawLabel(dyn_skip);
    try a.movRegReg(.rbx, .r13);
    try a.jmp(dyn_loop);
    try a.bindRawLabel(dyn_done);
    try a.movMemImm32(.r12, Ctx.DYN_LIST, 0);

    // Walk ARENA_HEAD
    const ar_loop = try a.label();
    const ar_done = try a.label();
    try a.movRegMem(.rbx, .r12, Ctx.ARENA_HEAD);
    try a.bindRawLabel(ar_loop);
    try a.testRegReg(.rbx, .rbx);
    try a.jcc(.e, ar_done);
    try a.movRegMem(.r13, .rbx, layout.ChunkHdr.NEXT);
    try a.movRegReg(.rdi, .rbx);
    try a.movRegMem(.rsi, .rbx, layout.ChunkHdr.SIZE);
    try a.movRegImm32(.rax, 11); // sys_munmap
    try a.syscall();
    try a.movRegReg(.rbx, .r13);
    try a.jmp(ar_loop);
    try a.bindRawLabel(ar_done);
    try a.movMemImm32(.r12, Ctx.ARENA_HEAD, 0);
    try a.movMemImm32(.r12, Ctx.ARENA_CUR, 0);
    try a.movMemImm32(.r12, Ctx.ARENA_END, 0);

    try a.pop(.r13);
    try a.pop(.rbx);
    try a.ret();

    const oom_exit = try a.label();
    if (need_oom) {
        const oom_msg = try a.label();
        const oom_skip = try a.label();
        try a.jmp(oom_skip);
        try a.bindRawLabel(oom_exit);
        // OOM -> stderr diagnostic + clean exit(1)
        try a.movRegImm32(.rax, 1); // sys_write
        try a.movRegImm32(.rdi, 2); // stderr
        try a.leaRip(.rsi, oom_msg);
        try a.movRegImm32(.rdx, 27);
        try a.syscall();
        try a.callLabel(rtl.cleanup_all);
        try a.movRegImm32(.rax, 60);
        try a.movRegImm32(.rdi, 1);
        try a.syscall();
        try a.bindRawLabel(oom_msg);
        try a.emitDataBytes("mahina: error: OutOfMemory\n");
        try a.bindRawLabel(oom_skip);
    }

    // `arena_alloc(rdi = size) -> rax = zeroed 16B-aligned ptr` (non-moving chunked slab!)
    if (need_arena_alloc) {
        try a.bindRawLabel(rtl.arena_alloc);
        const slow_chunk = try a.label();
        try a.movRegImm64(.rcx, @as(i64, 1) << 40);
        try a.cmpRegReg(.rdi, .rcx);
        try a.jcc(.a, slow_chunk);
        try a.addRegImm32(.rdi, 15);
        try a.andRegImm32(.rdi, -16);
        try a.movRegMem(.rax, .r12, Ctx.ARENA_CUR);
        try a.movRegReg(.rcx, .rax);
        try a.addRegReg(.rcx, .rdi);
        try a.cmpRegMem(.rcx, .r12, Ctx.ARENA_END);
        try a.jcc(.a, slow_chunk);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, slow_chunk);
        try a.movMemReg(.r12, Ctx.ARENA_CUR, .rcx);
        // Lazy-zero only the allocated slice when bumping from the initial stack-first arena slab!
        const fast_zeroed = try a.label();
        try a.movRegMem(.rcx, .r12, Ctx.ARENA_END);
        try a.cmpRegMem(.rcx, .r12, Ctx.ARENA_STACK_END);
        try a.jcc(.ne, fast_zeroed);
        try a.movRegReg(.rcx, .rdi);
        try a.shrRegImm8(.rcx, 3);
        try a.push(.rax);
        try a.movRegReg(.rdi, .rax);
        try a.xorRegReg(.rax, .rax);
        try a.repStosq();
        try a.pop(.rax);
        try a.bindRawLabel(fast_zeroed);
        try a.ret();

        try a.bindRawLabel(slow_chunk);
        try a.push(.rbx);
        try a.movRegReg(.rbx, .rdi); // aligned request size
        try a.movRegImm64(.rcx, @as(i64, 1) << 40);
        try a.cmpRegReg(.rbx, .rcx);
        try a.jcc(.a, oom_exit);
        // Doubling arena chunk size: target = clamp(prev_chunk_sz * 2, 64 KiB, 2 MiB),
        // chunk_sz = max(target, (req + 16 + 4095) & ~4095). Keeps small programs at 64 KiB
        // while eliminating dozens of extra sys_mmap syscalls on multi-MiB workloads.
        try a.movRegImm32(.rcx, Ctx.ARENA_CHUNK_SIZE);
        try a.movRegMem(.rax, .r12, Ctx.ARENA_HEAD);
        const no_prev_chk = try a.label();
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, no_prev_chk);
        try a.movRegMem(.rcx, .rax, layout.ChunkHdr.SIZE);
        try a.shlRegImm8(.rcx, 1);
        const cap_ok = try a.label();
        try a.cmpRegImm32(.rcx, 2 * 1024 * 1024);
        try a.jcc(.be, cap_ok);
        try a.movRegImm32(.rcx, 2 * 1024 * 1024);
        try a.bindRawLabel(cap_ok);
        const min_ok = try a.label();
        try a.cmpRegImm32(.rcx, Ctx.ARENA_CHUNK_SIZE);
        try a.jcc(.ae, min_ok);
        try a.movRegImm32(.rcx, Ctx.ARENA_CHUNK_SIZE);
        try a.bindRawLabel(min_ok);
        try a.bindRawLabel(no_prev_chk);
        try a.leaRegMem(.rsi, .rbx, layout.ChunkHdr.HEADER_SIZE + 4095);
        try a.andRegImm32(.rsi, -4096);
        const keep_sz = try a.label();
        try a.cmpRegReg(.rsi, .rcx);
        try a.jcc(.ae, keep_sz);
        try a.movRegReg(.rsi, .rcx);
        try a.bindRawLabel(keep_sz);
        try a.push(.rsi); // save chunk_sz
        try a.xorRegReg(.rdi, .rdi); // addr = NULL
        try a.movRegImm32(.rdx, 3); // PROT_READ | PROT_WRITE
        try a.movRegImm32(.r10, 0x22); // MAP_PRIVATE | MAP_ANONYMOUS
        try a.movRegImm32Sx(.r8, -1); // fd = -1
        try a.xorRegReg(.r9, .r9); // offset = 0
        try a.movRegImm32(.rax, 9); // sys_mmap
        try a.syscall();
        try a.pop(.rsi); // chunk_sz
        // Check mmap error (rax >= -4096 unsigned)
        try a.movRegImm64(.rcx, -4096);
        try a.cmpRegReg(.rax, .rcx);
        try a.jcc(.ae, oom_exit);
        // Link chunk header
        try a.movRegMem(.rcx, .r12, Ctx.ARENA_HEAD);
        try a.movMemReg(.rax, layout.ChunkHdr.NEXT, .rcx);
        try a.movMemReg(.rax, layout.ChunkHdr.SIZE, .rsi);
        try a.movMemReg(.r12, Ctx.ARENA_HEAD, .rax);
        // end = chunk + chunk_sz
        try a.leaRegMemSib(.rcx, .rax, .rsi, 1, 0);
        try a.movMemReg(.r12, Ctx.ARENA_END, .rcx);
        // ret_ptr = chunk + 16, cur = ret_ptr + rbx
        try a.addRegImm32(.rax, layout.ChunkHdr.HEADER_SIZE);
        try a.leaRegMemSib(.rcx, .rax, .rbx, 1, 0);
        try a.movMemReg(.r12, Ctx.ARENA_CUR, .rcx);
        try a.pop(.rbx);
        try a.ret();
    }

    // `dyn_mmap(rdi = size) -> rax = ptr, rdx = DynNode*`
    if (need_dyn_mmap) {
        try a.bindRawLabel(rtl.dyn_mmap);
        try a.push(.rbx);
        try a.push(.r13);
        try a.movRegImm64(.rcx, @as(i64, 1) << 40);
        try a.cmpRegReg(.rdi, .rcx);
        try a.jcc(.a, oom_exit);
        try a.addRegImm32(.rdi, 4095);
        try a.andRegImm32(.rdi, -4096);
        const non_zero_sz = try a.label();
        try a.testRegReg(.rdi, .rdi);
        try a.jcc(.ne, non_zero_sz);
        try a.movRegImm32(.rdi, 4096);
        try a.bindRawLabel(non_zero_sz);
        try a.movRegReg(.rbx, .rdi); // size
        try a.movRegReg(.rsi, .rbx);
        try a.xorRegReg(.rdi, .rdi);
        try a.movRegImm32(.rdx, 3);
        try a.movRegImm32(.r10, 0x22);
        try a.movRegImm32Sx(.r8, -1);
        try a.xorRegReg(.r9, .r9);
        try a.movRegImm32(.rax, 9);
        try a.syscall();
        try a.movRegImm64(.rcx, -4096);
        try a.cmpRegReg(.rax, .rcx);
        try a.jcc(.ae, oom_exit);
        try a.movRegReg(.r13, .rax); // ptr

        // Optional THP madvise for >= 2 MiB buffers
        const no_thp = try a.label();
        try a.cmpRegImm32(.rbx, 2 * 1024 * 1024);
        try a.jcc(.b, no_thp);
        try a.movRegReg(.rdi, .r13);
        try a.movRegReg(.rsi, .rbx);
        try a.movRegImm32(.rdx, 14); // MADV_HUGEPAGE
        try a.movRegImm32(.rax, 28); // sys_madvise
        try a.syscall();
        try a.bindRawLabel(no_thp);

        // Allocate DynNode in arena
        try a.movRegImm32(.rdi, layout.DynNode.BYTE_SIZE);
        try a.callLabel(rtl.arena_alloc);
        try a.movRegMem(.rcx, .r12, Ctx.DYN_LIST);
        try a.movMemReg(.rax, layout.DynNode.NEXT, .rcx);
        try a.movMemReg(.rax, layout.DynNode.SIZE, .rbx);
        try a.movMemReg(.rax, layout.DynNode.PTR, .r13);
        try a.movMemReg(.r12, Ctx.DYN_LIST, .rax);
        try a.movRegReg(.rdx, .rax); // DynNode*
        try a.movRegReg(.rax, .r13); // ptr
        try a.pop(.r13);
        try a.pop(.rbx);
        try a.ret();
    }

    // `dyn_mremap(rdi = DynNode*, rsi = new_size) -> rax = new_ptr` (zero-copy Linux mremap!)
    if (need_dyn_mremap) {
        try a.bindRawLabel(rtl.dyn_mremap);
        try a.push(.rbx);
        try a.push(.r13);
        try a.push(.r14);
        try a.movRegReg(.rbx, .rdi); // DynNode*
        try a.movRegImm64(.rcx, @as(i64, 1) << 40);
        try a.cmpRegReg(.rsi, .rcx);
        try a.jcc(.a, oom_exit);
        try a.addRegImm32(.rsi, 4095);
        try a.andRegImm32(.rsi, -4096);
        const mr_nz = try a.label();
        try a.testRegReg(.rsi, .rsi);
        try a.jcc(.ne, mr_nz);
        try a.movRegImm32(.rsi, 4096);
        try a.bindRawLabel(mr_nz);
        try a.movRegReg(.r13, .rsi); // new_size
        try a.movRegMem(.rdi, .rbx, layout.DynNode.PTR); // old_ptr
        try a.movRegMem(.rsi, .rbx, layout.DynNode.SIZE); // old_size
        try a.movRegReg(.rdx, .r13); // new_size
        try a.movRegImm32(.r10, 1); // MREMAP_MAYMOVE
        try a.movRegImm32(.rax, 25); // sys_mremap
        try a.syscall();
        try a.movRegImm64(.rcx, -4096);
        try a.cmpRegReg(.rax, .rcx);
        try a.jcc(.ae, oom_exit);
        try a.movRegReg(.r14, .rax); // new_ptr
        // Optional THP madvise when crossing 2 MiB threshold
        const mr_no_thp = try a.label();
        try a.cmpRegImm32(.r13, 2 * 1024 * 1024);
        try a.jcc(.b, mr_no_thp);
        try a.movRegMem(.rcx, .rbx, layout.DynNode.SIZE);
        try a.cmpRegImm32(.rcx, 2 * 1024 * 1024);
        try a.jcc(.ae, mr_no_thp);
        try a.movRegReg(.rdi, .r14);
        try a.movRegReg(.rsi, .r13);
        try a.movRegImm32(.rdx, 14); // MADV_HUGEPAGE
        try a.movRegImm32(.rax, 28); // sys_madvise
        try a.syscall();
        try a.bindRawLabel(mr_no_thp);
        try a.movMemReg(.rbx, layout.DynNode.PTR, .r14);
        try a.movMemReg(.rbx, layout.DynNode.SIZE, .r13);
        try a.movRegReg(.rax, .r14);
        try a.pop(.r14);
        try a.pop(.r13);
        try a.pop(.rbx);
        try a.ret();
    }

    // `buf_alloc(rdi = min_bytes) -> rax = zeroed ptr, rdx = DynNode* or 0, rcx = bucket_p1 (1..10) or 0`
    if (need_buf_alloc) {
        try a.bindRawLabel(rtl.buf_alloc);
        const ba_mmap = try a.label();
        try a.cmpRegImm32(.rdi, 32768);
        try a.jcc(.a, ba_mmap);
        try a.push(.rbx);
        try a.push(.r13);
        // Compute power-of-2 bucket b in 0..9 (size = 64 << b >= max(64, min_bytes))
        try a.xorRegReg(.rbx, .rbx); // b = 0
        const ba_got_b = try a.label();
        try a.cmpRegImm32(.rdi, 64);
        try a.jcc(.be, ba_got_b);
        try a.leaRegMem(.rdx, .rdi, -1);
        try a.bsrRegReg32(.rbx, .rdx);
        try a.subRegImm32(.rbx, 5); // 6..14 -> 1..9
        try a.bindRawLabel(ba_got_b);
        try a.movRegImm32(.r13, 64);
        try a.movRegReg(.rcx, .rbx);
        try a.shlRegCl(.r13); // sz = 64 << b
        // Pop from Ctx.BUF_FREE[b] if non-empty
        try a.loadRegMemSib(.rax, .r12, .rbx, 8, false, Ctx.BUF_FREE);
        const ba_miss = try a.label();
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, ba_miss);
        try a.movRegMem(.rdx, .rax, 0);
        try a.storeMemSibReg(.r12, .rbx, 8, Ctx.BUF_FREE, .rdx);
        // Zero sz bytes
        try a.push(.rax);
        try a.movRegReg(.rdi, .rax);
        try a.movRegReg(.rcx, .r13);
        try a.shrRegImm8(.rcx, 3);
        try a.xorRegReg(.rax, .rax);
        try a.repStosq();
        try a.pop(.rax);
        try a.xorRegReg(.rdx, .rdx);
        try a.leaRegMem(.rcx, .rbx, 1); // bucket_p1 = b + 1
        try a.pop(.r13);
        try a.pop(.rbx);
        try a.ret();
        try a.bindRawLabel(ba_miss);
        try a.movRegReg(.rdi, .r13);
        try a.callLabel(rtl.arena_alloc);
        try a.xorRegReg(.rdx, .rdx);
        try a.leaRegMem(.rcx, .rbx, 1);
        try a.pop(.r13);
        try a.pop(.rbx);
        try a.ret();
        try a.bindRawLabel(ba_mmap);
        try a.callLabel(rtl.dyn_mmap);
        try a.xorRegReg(.rcx, .rcx);
        try a.ret();
    }

    // `buf_free(rdi = ptr, rsi = dyn_node, rdx = bucket_p1)`
    if (need_buf_free) {
        try a.bindRawLabel(rtl.buf_free);
        const bf_chk_fl = try a.label();
        const bf_done = try a.label();
        try a.testRegReg(.rsi, .rsi);
        try a.jcc(.e, bf_chk_fl);
        try a.movRegReg(.rdi, .rsi);
        try a.jmp(rtl.dyn_munmap);
        try a.bindRawLabel(bf_chk_fl);
        try a.testRegReg(.rdi, .rdi);
        try a.jcc(.e, bf_done);
        try a.testRegReg(.rdx, .rdx);
        try a.jcc(.e, bf_done);
        try a.cmpRegImm32(.rdx, 10);
        try a.jcc(.a, bf_done);
        try a.subRegImm32(.rdx, 1);
        try a.loadRegMemSib(.rax, .r12, .rdx, 8, false, Ctx.BUF_FREE);
        try a.movMemReg(.rdi, 0, .rax);
        try a.storeMemSibReg(.r12, .rdx, 8, Ctx.BUF_FREE, .rdi);
        try a.bindRawLabel(bf_done);
        try a.ret();
    }

    // `dyn_munmap(rdi = DynNode*)`
    if (need_dyn_munmap) {
        try a.bindRawLabel(rtl.dyn_munmap);
        const dm_done = try a.label();
        try a.testRegReg(.rdi, .rdi);
        try a.jcc(.e, dm_done);
        try a.push(.rbx);
        try a.movRegReg(.rbx, .rdi);
        try a.movRegMem(.rdi, .rbx, layout.DynNode.PTR);
        const dm_pop = try a.label();
        try a.testRegReg(.rdi, .rdi);
        try a.jcc(.e, dm_pop);
        try a.movRegMem(.rsi, .rbx, layout.DynNode.SIZE);
        try a.movMemImm32(.rbx, layout.DynNode.PTR, 0);
        try a.movMemImm32(.rbx, layout.DynNode.SIZE, 0);
        try a.movRegImm32(.rax, 11);
        try a.syscall();
        try a.bindRawLabel(dm_pop);
        try a.pop(.rbx);
        try a.bindRawLabel(dm_done);
        try a.ret();
    }

    // `ensure_all_res(rdi = needed_slots)`
    if (need_ensure_all_res) {
        try a.bindRawLabel(rtl.ensure_all_res);
        const ar_ok = try a.label();
        try a.cmpRegMem(.rdi, .r12, Ctx.ALL_RES_CAP);
        try a.jcc(.be, ar_ok);
        try a.push(.rbx);
        try a.push(.r13);
        try a.push(.r14);
        // new_cap = max(64, needed * 2)
        try a.movRegReg(.rbx, .rdi);
        try a.shlRegImm8(.rbx, 1);
        const cap_big = try a.label();
        try a.cmpRegImm32(.rbx, 64);
        try a.jcc(.ae, cap_big);
        try a.movRegImm32(.rbx, 64);
        try a.bindRawLabel(cap_big);
        try a.movRegReg(.rdi, .rbx);
        try a.shlRegImm8(.rdi, 4); // * 16 bytes
        try a.callLabel(rtl.dyn_mmap);
        try a.movRegReg(.r13, .rax); // new_ptr
        // Copy old entries if any
        try a.movRegMem(.rsi, .r12, Ctx.ALL_RES_PTR);
        const no_copy = try a.label();
        try a.testRegReg(.rsi, .rsi);
        try a.jcc(.e, no_copy);
        try a.movRegMem(.rcx, .r12, Ctx.ALL_RES_COUNT);
        try a.testRegReg(.rcx, .rcx);
        try a.jcc(.e, no_copy);
        try a.shlRegImm8(.rcx, 1); // 2 qwords per slot
        try a.movRegReg(.rdi, .r13);
        try a.repMovsq();
        try a.bindRawLabel(no_copy);
        try a.movMemReg(.r12, Ctx.ALL_RES_PTR, .r13);
        try a.movMemReg(.r12, Ctx.ALL_RES_CAP, .rbx);
        try a.pop(.r14);
        try a.pop(.r13);
        try a.pop(.rbx);
        try a.bindRawLabel(ar_ok);
        try a.movRegMem(.rax, .r12, Ctx.ALL_RES_PTR);
        try a.ret();
    }

    // `prep_all_res_args(rdi = &rbp[regPayloadOff(ins.a + 1)], rsi = ins.a + 1) -> (rsi = args_ptr, rdx = nargs)`
    // Reuses `ALL_RES_PTR` in-place via `ensure_all_res` (zero arena leaks in loops, compact call sites).
    if (need_prep_all_res) {
        try a.bindRawLabel(rtl.prep_all_res_args);
        const no_pfx = try a.label();
        try a.movRegMem(.rax, .r12, Ctx.SCRATCH_0); // ALL_RES_BASE
        try a.cmpRegReg(.rax, .rsi);
        try a.jcc(.be, no_pfx);
        // Non-empty prefix: prefix = rax - rsi, suffix = ALL_RES_COUNT, total = prefix + suffix
        try a.push(.rbx);
        try a.push(.r13);
        try a.push(.r14);
        try a.push(.r15);
        try a.movRegReg(.rbx, .rdi); // rbx = &rbp[regPayloadOff(ins.a + 1)]
        try a.subRegReg(.rax, .rsi);
        try a.movRegReg(.r13, .rax); // r13 = prefix
        try a.movRegMem(.r14, .r12, Ctx.ALL_RES_COUNT); // r14 = suffix
        try a.leaRegMemSib(.r15, .r13, .r14, 1, 0); // r15 = total
        try a.movRegReg(.rdi, .r15);
        try a.callLabel(rtl.ensure_all_res); // rax = ALL_RES_PTR (with suffix preserved at [0..r14))
        // Shift suffix `[0..r14)` up to `[r13..r13+r14)` backwards so overlap is exact.
        try a.movRegReg(.rcx, .r14);
        const sh_lp = try a.label();
        const sh_dn = try a.label();
        try a.bindRawLabel(sh_lp);
        try a.testRegReg(.rcx, .rcx);
        try a.jcc(.e, sh_dn);
        try a.subRegImm32(.rcx, 1);
        try a.movRegReg(.r8, .rcx);
        try a.shlRegImm8(.r8, 4);
        try a.leaRegMemSib(.r9, .rax, .r8, 1, 0);
        try a.movRegMem(.r10, .r9, 0);
        try a.movRegMem(.r11, .r9, 8);
        try a.leaRegMemSib(.rdx, .rcx, .r13, 1, 0);
        try a.shlRegImm8(.rdx, 4);
        try a.leaRegMemSib(.r9, .rax, .rdx, 1, 0);
        try a.movMemReg(.r9, 0, .r10);
        try a.movMemReg(.r9, 8, .r11);
        try a.jmp(sh_lp);
        try a.bindRawLabel(sh_dn);
        // Copy prefix `k = 0..r13-1` from `[rbx - k*16]` to `ALL_RES_PTR[k]`.
        try a.xorRegReg(.rcx, .rcx);
        const pf_lp = try a.label();
        const pf_dn = try a.label();
        try a.bindRawLabel(pf_lp);
        try a.cmpRegReg(.rcx, .r13);
        try a.jcc(.ae, pf_dn);
        try a.movRegReg(.r8, .rcx);
        try a.shlRegImm8(.r8, 4);
        try a.movRegReg(.r9, .rbx);
        try a.subRegReg(.r9, .r8);
        try a.movRegMem(.r10, .r9, 0);
        try a.movRegMem(.r11, .r9, 8);
        try a.leaRegMemSib(.r9, .rax, .r8, 1, 0);
        try a.movMemReg(.r9, 0, .r10);
        try a.movMemReg(.r9, 8, .r11);
        try a.incReg(.rcx);
        try a.jmp(pf_lp);
        try a.bindRawLabel(pf_dn);
        try a.movRegReg(.rsi, .rax);
        try a.movRegReg(.rdx, .r15);
        try a.pop(.r15);
        try a.pop(.r14);
        try a.pop(.r13);
        try a.pop(.rbx);
        try a.ret();

        try a.bindRawLabel(no_pfx);
        try a.movRegMem(.rsi, .r12, Ctx.ALL_RES_PTR);
        try a.movRegMem(.rdx, .r12, Ctx.ALL_RES_COUNT);
        try a.ret();
    }
}

// ---------------------------------------------------------------------------
// 2. Print & `arg` Helpers (wrapping Phase 1 `cli_print_rt` cleanly)
// ---------------------------------------------------------------------------

fn emitPrintEnter(a: *CheckedAsm) !void {
    try a.push(.rbp);
    try a.push(.rbx);
    try a.push(.r12);
    try a.push(.r13);
    try a.push(.r14);
    try a.push(.r15);
    try a.movMemReg(.r12, Ctx.SCRATCH_3, .rbp); // save caller frame for HostError traceback
    try a.movRegReg(.rbp, .r12);
    try a.movRegMem(.r13, .r12, Ctx.PRINT_BUF); // tty flag
    try a.movRegMem(.r14, .r12, Ctx.PRINT_END); // r12 + 4096
    try a.movRegMem(.r15, .r12, Ctx.PRINT_CUR); // cursor
}

fn emitPrintLeave(a: *CheckedAsm) !void {
    try a.movRegMem(.r12, .rsp, 24); // restore r12 (cli_print_float clobbers r12!)
    try a.movMemReg(.r12, Ctx.PRINT_CUR, .r15);
    try a.pop(.r15);
    try a.pop(.r14);
    try a.pop(.r13);
    try a.pop(.r12);
    try a.pop(.rbx);
    try a.pop(.rbp);
    try a.ret();
}

fn emitPrintAndArgHelpers(a: *CheckedAsm, rtl: *const RtLabels) !void {
    const need_print_val = a.isLabelReferenced(rtl.print_val);
    const need_print_tab = a.isLabelReferenced(rtl.print_tab);
    const need_print_nl = a.isLabelReferenced(rtl.print_nl);
    const need_builtin_print = a.isLabelReferenced(rtl.builtin_print);
    const need_print_rt = need_print_val or need_print_tab or need_print_nl or need_builtin_print or
        a.isLabelReferenced(rtl.print_flush) or
        a.isLabelReferenced(rtl.print.integer) or
        a.isLabelReferenced(rtl.print.float) or
        a.isLabelReferenced(rtl.print.span);
    const need_arg_get = a.isLabelReferenced(rtl.arg_get);

    if (need_print_rt) {
        try a.emitPrintRt(rtl.print, .{
            .integer = true,
            .floats = 1,
            .span = true,
            .direct_span = true,
        });

        // Bind `rtl.print.exit` (reached on stdout write error, e.g. -EPIPE) -> HostError fault.
        const host_err_msg = try a.label();
        try a.bindRawLabel(rtl.print.exit);
        try a.movRegReg(.r12, .rbp); // cli_print_rt preserves rbp == RuntimeCtx*
        try a.movMemReg(.r12, Ctx.PRINT_CUR, .r12); // do not re-flush broken stdout
        try a.movRegMem(.rbp, .r12, Ctx.SCRATCH_3);
        try a.xorRegReg(.rcx, .rcx);
        const he_no_fid = try a.label();
        try a.testRegReg(.rbp, .rbp);
        try a.jcc(.e, he_no_fid);
        try a.movRegMem32(.rcx, .rbp, layout.FrameHdr.FUNC_AND_LINE);
        try a.bindRawLabel(he_no_fid);
        try a.movRegMem(.rdx, .r12, Ctx.FAULT_LINE);
        const he_line_ok = try a.label();
        try a.testRegReg(.rdx, .rdx);
        try a.jcc(.ne, he_line_ok);
        try a.movRegImm32(.rdx, 1);
        try a.bindRawLabel(he_line_ok);
        try a.leaRip(.rdi, host_err_msg);
        try a.movRegImm32(.rsi, 9);
        try a.jmp(rtl.fault_common);
        try a.bindRawLabel(host_err_msg);
        try a.emitDataBytes("HostError");

        try a.bindRawLabel(rtl.print_flush);
        try emitPrintEnter(a);
        try a.callLabel(rtl.print.flush);
        try emitPrintLeave(a);

        try a.bindRawLabel(rtl.print_tab);
        try emitPrintEnter(a);
        try a.callLabel(rtl.print.tab);
        try emitPrintLeave(a);

        try a.bindRawLabel(rtl.print_nl);
        try emitPrintEnter(a);
        try a.callLabel(rtl.print.line);
        try emitPrintLeave(a);

        // `print_val(rdi = payload, rsi = tag)`
        try a.bindRawLabel(rtl.print_val);
        try emitPrintEnter(a);
        const l_int = try a.label();
        const l_flt = try a.label();
        const l_bool = try a.label();
        const l_str = try a.label();
        const l_bad = try a.label();
        const l_done = try a.label();

        try a.cmpRegImm32(.rsi, @backingInt(cfg.ValTag.int));
        try a.jcc(.e, l_int);
        try a.cmpRegImm32(.rsi, @backingInt(cfg.ValTag.float));
        try a.jcc(.e, l_flt);
        try a.cmpRegImm32(.rsi, @backingInt(cfg.ValTag.boolean));
        try a.jcc(.e, l_bool);
        try a.cmpRegImm32(.rsi, @backingInt(cfg.ValTag.string));
        try a.jcc(.e, l_str);
        try a.testRegReg(.rsi, .rsi);
        try a.jcc(.ne, l_bad);

        // nil
        try a.leaRip(.rsi, rtl.str_nil);
        try a.addRegImm32(.rsi, StrObj.BYTES);
        try a.movRegImm32(.rdx, 3);
        try a.callLabel(rtl.print.span);
        try a.jmp(l_done);

        try a.bindRawLabel(l_int);
        try a.callLabel(rtl.print.integer);
        try a.jmp(l_done);

        try a.bindRawLabel(l_flt);
        try a.movqXmmReg(cache.xmm0, .rdi);
        try a.callLabel(rtl.print.float);
        try a.jmp(l_done);

        try a.bindRawLabel(l_bool);
        const b_false = try a.label();
        try a.testRegReg(.rdi, .rdi);
        try a.jcc(.e, b_false);
        try a.leaRip(.rsi, rtl.str_true);
        try a.addRegImm32(.rsi, StrObj.BYTES);
        try a.movRegImm32(.rdx, 4);
        try a.callLabel(rtl.print.span);
        try a.jmp(l_done);
        try a.bindRawLabel(b_false);
        try a.leaRip(.rsi, rtl.str_false);
        try a.addRegImm32(.rsi, StrObj.BYTES);
        try a.movRegImm32(.rdx, 5);
        try a.callLabel(rtl.print.span);
        try a.jmp(l_done);

        try a.bindRawLabel(l_str);
        try a.movRegMem(.rdx, .rdi, StrObj.LEN);
        try a.leaRegMem(.rsi, .rdi, StrObj.BYTES);
        try a.callLabel(rtl.print.span);
        try a.jmp(l_done);

        // `u_proof` refuses any `print` of a possible table or function: trap instead of printing nil.
        try a.bindRawLabel(l_bad);
        try a.ud2();

        try a.bindRawLabel(l_done);
        try emitPrintLeave(a);

        // `builtin_print(rsi = args_ptr, rdx = nargs)`
        if (need_builtin_print) {
            try a.bindRawLabel(rtl.builtin_print);
            try a.push(.rbx);
            try a.push(.r13);
            try a.push(.r14);
            try a.movRegReg(.rbx, .rsi);
            try a.movRegReg(.r13, .rdx);
            try a.xorRegReg(.r14, .r14);
            const bp_lp = try a.label();
            const bp_dn = try a.label();
            const bp_nt = try a.label();
            try a.bindRawLabel(bp_lp);
            try a.cmpRegReg(.r14, .r13);
            try a.jcc(.ae, bp_dn);
            try a.testRegReg(.r14, .r14);
            try a.jcc(.e, bp_nt);
            try a.callLabel(rtl.print_tab);
            try a.bindRawLabel(bp_nt);
            try a.movRegReg(.rax, .r14);
            try a.shlRegImm8(.rax, 4);
            try a.addRegReg(.rax, .rbx);
            try a.movRegMem(.rdi, .rax, 0);
            try a.movRegMem(.rsi, .rax, 8);
            try a.callLabel(rtl.print_val);
            try a.incReg(.r14);
            try a.jmp(bp_lp);
            try a.bindRawLabel(bp_dn);
            try a.callLabel(rtl.print_nl);
            try a.pop(.r14);
            try a.pop(.r13);
            try a.pop(.rbx);
            try a.xorRegReg(.rax, .rax);
            try a.xorRegReg(.rdx, .rdx);
            try a.movMemImm32(.r12, Ctx.ALL_RES_COUNT, 0);
            try a.ret();
        }
    } else if (a.isLabelReferenced(rtl.print_flush)) {
        try a.bindRawLabel(rtl.print_flush);
        try a.ret();
    }

    // `arg_get(rdi = i64 idx) -> rax = StrObj*, rdx = ValTag`
    // In Mahina CLI, `argv[0]` is executable/script -> `arg[0]` = script path (`argv[0]`),
    // `arg[1..argc-1]` = `argv[1..argc-1]`! Wait: in standalone AOT ELF, Linux `argv[0]` is the
    // binary itself and `argv[1]` is the first user arg, matching `arg[1]`!
    if (need_arg_get) {
        try a.bindRawLabel(rtl.arg_get);
        const ret_nil = try a.label();
        try a.cmpRegImm32(.rdi, 0);
        try a.jcc(.l, ret_nil);
        try a.cmpRegMem(.rdi, .r12, Ctx.ARGC);
        try a.jcc(.ge, ret_nil);

        try a.push(.rbx);
        try a.push(.r13);
        try a.push(.r14);
        // Load cstr = argv[rdi]
        try a.movRegMem(.rax, .r12, Ctx.ARGV);
        try a.loadRegMemSib(.rbx, .rax, .rdi, 8, false, 0);
        try a.testRegReg(.rbx, .rbx);
        const pop_nil = try a.label();
        try a.jcc(.e, pop_nil);

        // Compute strlen(rbx) and FNV-1a hash32 simultaneously
        try a.xorRegReg(.r13, .r13); // len
        try a.movRegImm32(.r14, 2166136261); // fnv1a basis
        const slen_loop = try a.label();
        const slen_done = try a.label();
        try a.bindRawLabel(slen_loop);
        try a.loadRegMemSib(.rax, .rbx, .r13, 1, false, 0);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, slen_done);
        try a.xorRegReg(.r14, .rax);
        try a.imulRegRegImm32(.r14, .r14, 16777619);
        try a.andRegImm32(.r14, -1); // keep 32-bit
        try a.incReg(.r13);
        try a.jmp(slen_loop);
        try a.bindRawLabel(slen_done);
        try a.movRegReg32(.r14, .r14);
        const hash_nz = try a.label();
        try a.testRegReg(.r14, .r14);
        try a.jcc(.ne, hash_nz);
        try a.movRegImm32(.r14, 1);
        try a.bindRawLabel(hash_nz);

        // Allocate StrObj in arena: 16 + len + 1
        try a.leaRegMem(.rdi, .r13, StrObj.HEADER_SIZE + 1);
        try a.callLabel(rtl.arena_alloc);
        try a.movMemReg(.rax, StrObj.LEN, .r13);
        try a.movMemReg32(.rax, StrObj.HASH, .r14);
        // Copy bytes
        try a.push(.rax);
        try a.leaRegMem(.rdi, .rax, StrObj.BYTES);
        try a.movRegReg(.rsi, .rbx);
        try a.movRegReg(.rcx, .r13);
        try a.repMovsb();
        try a.movByteMemImm(.rdi, 0, 0);
        try a.pop(.rax);
        try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.string));
        try a.pop(.r14);
        try a.pop(.r13);
        try a.pop(.rbx);
        try a.ret();

        try a.bindRawLabel(pop_nil);
        try a.pop(.r14);
        try a.pop(.r13);
        try a.pop(.rbx);
        try a.bindRawLabel(ret_nil);
        try a.xorRegReg(.rax, .rax);
        try a.xorRegReg(.rdx, .rdx);
        try a.ret();
    }
}

// ---------------------------------------------------------------------------
// 3. String & Conversion Helpers (`str_eq`, `str_cmp`, `tonumber`, `type`)
// ---------------------------------------------------------------------------

fn emitStringHelpers(a: *CheckedAsm, rtl: *const RtLabels) !void {
    const need_tonumber = a.isLabelReferenced(rtl.builtin_tonumber) or a.isLabelReferenced(rtl.num_parse_leaf);
    const need_btype = a.isLabelReferenced(rtl.builtin_type);
    const need_str_cmp = a.isLabelReferenced(rtl.str_cmp);
    const need_str_eq = a.isLabelReferenced(rtl.str_eq);

    // `str_eq(rdi = StrObj* a, rsi = StrObj* b) -> rax = 0/1`
    if (need_str_eq) {
        try a.bindRawLabel(rtl.str_eq);
        const eq_true = try a.label();
        const eq_false = try a.label();
        try a.cmpRegReg(.rdi, .rsi);
        try a.jcc(.e, eq_true);
        try a.movRegMem(.rcx, .rdi, StrObj.LEN);
        try a.cmpRegMem(.rcx, .rsi, StrObj.LEN);
        try a.jcc(.ne, eq_false);
        try a.movRegMem32(.rax, .rdi, StrObj.HASH);
        try a.movRegMem32(.rdx, .rsi, StrObj.HASH);
        try a.cmpRegReg(.rax, .rdx);
        try a.jcc(.ne, eq_false);
        try a.xorRegReg(.r8, .r8);
        const eq_loop = try a.label();
        try a.bindRawLabel(eq_loop);
        try a.cmpRegReg(.r8, .rcx);
        try a.jcc(.ae, eq_true);
        try a.loadRegMemSib(.rax, .rdi, .r8, 1, false, StrObj.BYTES);
        try a.loadRegMemSib(.rdx, .rsi, .r8, 1, false, StrObj.BYTES);
        try a.cmpRegReg(.rax, .rdx);
        try a.jcc(.ne, eq_false);
        try a.incReg(.r8);
        try a.jmp(eq_loop);
        try a.bindRawLabel(eq_true);
        try a.movRegImm32(.rax, 1);
        try a.ret();
        try a.bindRawLabel(eq_false);
        try a.xorRegReg(.rax, .rax);
        try a.ret();
    }

    // `str_cmp(rdi = StrObj* a, rsi = StrObj* b) -> rax (<0, 0, >0)`
    if (need_str_cmp) {
        try a.bindRawLabel(rtl.str_cmp);
        try a.movRegMem(.rcx, .rdi, StrObj.LEN);
        try a.movRegMem(.r9, .rsi, StrObj.LEN);
        try a.movRegReg(.r10, .rcx);
        const cmp_min_ok = try a.label();
        try a.cmpRegReg(.r10, .r9);
        try a.jcc(.be, cmp_min_ok);
        try a.movRegReg(.r10, .r9);
        try a.bindRawLabel(cmp_min_ok);
        try a.xorRegReg(.r8, .r8);
        const cmp_loop = try a.label();
        const cmp_len = try a.label();
        try a.bindRawLabel(cmp_loop);
        try a.cmpRegReg(.r8, .r10);
        try a.jcc(.ae, cmp_len);
        try a.loadRegMemSib(.rax, .rdi, .r8, 1, false, StrObj.BYTES);
        try a.loadRegMemSib(.rdx, .rsi, .r8, 1, false, StrObj.BYTES);
        try a.subRegReg(.rax, .rdx);
        const cmp_ret = try a.label();
        try a.jcc(.ne, cmp_ret);
        try a.incReg(.r8);
        try a.jmp(cmp_loop);
        try a.bindRawLabel(cmp_len);
        try a.movRegReg(.rax, .rcx);
        try a.subRegReg(.rax, .r9);
        try a.bindRawLabel(cmp_ret);
        try a.ret();
    }

    // `builtin_type(rdi = val, rsi = tag) -> rax = StrObj*`
    if (need_btype) {
        try a.bindRawLabel(rtl.builtin_type);
        const bt_int = try a.label();
        const bt_bool = try a.label();
        const bt_str = try a.label();
        const bt_tbl = try a.label();
        const bt_fn = try a.label();
        try a.cmpRegImm32(.rsi, @backingInt(cfg.ValTag.int));
        try a.jcc(.e, bt_int);
        try a.cmpRegImm32(.rsi, @backingInt(cfg.ValTag.float));
        try a.jcc(.e, bt_int);
        try a.cmpRegImm32(.rsi, @backingInt(cfg.ValTag.boolean));
        try a.jcc(.e, bt_bool);
        try a.cmpRegImm32(.rsi, @backingInt(cfg.ValTag.string));
        try a.jcc(.e, bt_str);
        try a.cmpRegImm32(.rsi, @backingInt(cfg.ValTag.table));
        try a.jcc(.e, bt_tbl);
        try a.cmpRegImm32(.rsi, @backingInt(cfg.ValTag.closure));
        try a.jcc(.e, bt_fn);
        try a.cmpRegImm32(.rsi, @backingInt(cfg.ValTag.builtin));
        try a.jcc(.e, bt_fn);
        try a.leaRip(.rax, rtl.str_nil);
        try a.ret();
        try a.bindRawLabel(bt_int);
        try a.leaRip(.rax, rtl.str_number);
        try a.ret();
        try a.bindRawLabel(bt_bool);
        try a.leaRip(.rax, rtl.str_boolean);
        try a.ret();
        try a.bindRawLabel(bt_str);
        try a.leaRip(.rax, rtl.str_string);
        try a.ret();
        try a.bindRawLabel(bt_tbl);
        try a.leaRip(.rax, rtl.str_table);
        try a.ret();
        try a.bindRawLabel(bt_fn);
        const bt_real_fn = try a.label();
        try a.cmpRegImm32(.rsi, @backingInt(cfg.ValTag.builtin));
        try a.jcc(.ne, bt_real_fn);
        try a.cmpRegImm32(.rdi, @backingInt(cfg.BuiltinId.ns_arg));
        try a.jcc(.b, bt_real_fn);
        try a.cmpRegImm32(.rdi, @backingInt(cfg.BuiltinId.ns_math));
        try a.jcc(.a, bt_real_fn);
        try a.leaRip(.rax, rtl.str_table);
        try a.ret();
        try a.bindRawLabel(bt_real_fn);
        try a.leaRip(.rax, rtl.str_function);
        try a.ret();
    }

    // Phase 1 `cli_number_parse` + `builtin_tonumber(rdi=val, rsi=tag, rdx=base_val, rcx=base_tag) -> rax=bits, rdx=tag, r9=fault`
    if (need_tonumber) {
        try a.alignLeaf64();
        try a.bindRawLabel(rtl.num_parse_leaf);
        try a.emitNumberParse(true);

        try a.bindRawLabel(rtl.builtin_tonumber);
        const tn_has_base = try a.label();
        const tn_str = try a.label();
        const tn_num = try a.label();
        const tn_nil = try a.label();
        const tn_bad_base = try a.label();
        try a.xorRegReg(.r9, .r9);
        try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.nil));
        try a.jcc(.ne, tn_has_base);
        // 1-arg tonumber(x)
        try a.cmpRegImm32(.rsi, @backingInt(cfg.ValTag.int));
        try a.jcc(.e, tn_num);
        try a.cmpRegImm32(.rsi, @backingInt(cfg.ValTag.float));
        try a.jcc(.e, tn_num);
        try a.cmpRegImm32(.rsi, @backingInt(cfg.ValTag.string));
        try a.jcc(.e, tn_str);
        try a.jmp(tn_nil);

        try a.bindRawLabel(tn_num);
        try a.movRegReg(.rax, .rdi);
        try a.movRegReg(.rdx, .rsi);
        try a.ret();

        try a.bindRawLabel(tn_str);
        try a.movRegMem(.rsi, .rdi, StrObj.LEN);
        try a.addRegImm32(.rdi, StrObj.BYTES);
        try a.xorRegReg(.rdx, .rdx);
        try a.callLabel(rtl.num_parse_leaf);
        try a.xorRegReg(.r9, .r9);
        try a.ret();

        try a.bindRawLabel(tn_has_base);
        // 2-arg tonumber(s, base), matching src/stdlib/basic.zig bToNumber order:
        //   1. base must be an integer (or exact-integer float in i64 range):
        //      r9=2 (number expected, got r10/r11), r9=3 (number has no integer representation)
        //   2. arg #1 must be a string: r9=4 (string expected, got r10/r11)
        //   3. base must be in [2, 36]: r9=1 (base out of range)
        const tn_base_ok = try a.label();
        const tn_base_not_num = try a.label();
        const tn_base_no_irepr = try a.label();
        const tn_arg1_not_str = try a.label();
        try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.int));
        try a.jcc(.e, tn_base_ok);
        try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.float));
        try a.jcc(.ne, tn_base_not_num);
        // Float base: must equal trunc(x) and fit in [-2^63, 2^63).
        try a.movqXmmReg(cache.xmm0, .rdx);
        try a.roundsdRegReg(cache.xmm1, cache.xmm0, 11); // round toward zero
        try a.ucomisdRegReg(cache.xmm0, cache.xmm1);
        try a.jcc(.p, tn_base_no_irepr);
        try a.jcc(.ne, tn_base_no_irepr);
        const tn_min63 = try a.constF64(@bitCast(@as(f64, -0x1p63)));
        const tn_max63 = try a.constF64(@bitCast(@as(f64, 0x1p63)));
        try a.ucomisdRegRip(cache.xmm0, tn_min63);
        try a.jcc(.b, tn_base_no_irepr);
        try a.ucomisdRegRip(cache.xmm0, tn_max63);
        try a.jcc(.ae, tn_base_no_irepr);
        try a.cvttsd2siRegReg(.rdx, cache.xmm0);

        try a.bindRawLabel(tn_base_ok);
        // Step 2: first arg must be string
        try a.cmpRegImm32(.rsi, @backingInt(cfg.ValTag.string));
        try a.jcc(.ne, tn_arg1_not_str);
        // Step 3: base must be in [2, 36]
        try a.cmpRegImm32(.rdx, 2);
        try a.jcc(.l, tn_bad_base);
        try a.cmpRegImm32(.rdx, 36);
        try a.jcc(.g, tn_bad_base);
        try a.movRegMem(.rsi, .rdi, StrObj.LEN);
        try a.addRegImm32(.rdi, StrObj.BYTES);
        try a.callLabel(rtl.num_parse_leaf);
        try a.xorRegReg(.r9, .r9);
        try a.ret();

        try a.bindRawLabel(tn_nil);
        try a.xorRegReg(.rax, .rax);
        try a.xorRegReg(.rdx, .rdx);
        try a.ret();

        try a.bindRawLabel(tn_bad_base);
        try a.movRegImm32(.r9, 1);
        try a.ret();

        try a.bindRawLabel(tn_base_not_num);
        try a.movRegReg(.r10, .rcx);
        try a.movRegReg(.r11, .rdx);
        try a.movRegImm32(.r9, 2);
        try a.ret();

        try a.bindRawLabel(tn_base_no_irepr);
        try a.movRegImm32(.r9, 3);
        try a.ret();

        try a.bindRawLabel(tn_arg1_not_str);
        try a.movRegReg(.r10, .rsi);
        try a.movRegReg(.r11, .rdi);
        try a.movRegImm32(.r9, 4);
        try a.ret();
    }
}

// ---------------------------------------------------------------------------
// 4. Numeric & Math Helpers (G6/G7 `pow_f64`, `fmod_f64`, `floordiv_f64`, `poly_arith`, `poly_cmp`)
// ---------------------------------------------------------------------------

fn emitLdexpF64(a: *CheckedAsm, ldexp_lbl: Label) !void {
    // Exact Zig 0.17 `std.math.ldexp(f64, x, n)`:
    // Input: xmm0 = x (f64), rdi = n (i64, signed i32 range).
    // Output: xmm0 = ldexp(x, n). Preserves rbx, rbp, r12..r15, xmm1..xmm15.
    try a.bindRawLabel(ldexp_lbl);
    const ret_x = try a.label();
    const not_sub = try a.label();
    const n_neg = try a.label();
    const pos_ovf = try a.label();
    const pos_sub = try a.label();
    const pos_shift_norm = try a.label();
    const neg_underflow = try a.label();
    const neg_zero = try a.label();
    const neg_no_imp = try a.label();
    const neg_not_tie = try a.label();

    try a.movqRegXmm(.rax, cache.xmm0); // repr
    try a.movRegImm64(.r8, @bitCast(@as(u64, 0x8000000000000000)));
    try a.andRegReg(.r8, .rax); // sign_bit
    try a.movRegReg(.r9, .rax);
    try a.shlRegImm8(.r9, 1); // repr << 1
    try a.testRegReg(.r9, .r9);
    try a.jcc(.e, ret_x); // +-0.0
    try a.movRegReg(.rdx, .r9);
    try a.shrRegImm8(.rdx, 53); // biased exponent (0..2047)
    try a.cmpRegImm32(.rdx, 2047);
    try a.jcc(.e, ret_x); // +-inf or NaN
    try a.testRegReg(.rdx, .rdx);
    try a.jcc(.ne, not_sub);
    // Subnormal: exponent = 11 - clz(repr << 1) = bsr(repr << 1) - 52
    try a.bsrRegReg(.rdx, .r9);
    try a.subRegImm32(.rdx, 52);
    try a.bindRawLabel(not_sub);

    // Branch on n >= 0 vs n < 0
    try a.testRegReg(.rdi, .rdi);
    try a.jcc(.s, n_neg);

    // n >= 0: if n > 2046 - exponent => overflow (+-inf)
    try a.movRegImm32(.rsi, 2046);
    try a.subRegReg(.rsi, .rdx);
    try a.cmpRegReg(.rdi, .rsi);
    try a.jcc(.g, pos_ovf);

    // rsi = exponent + n
    try a.movRegReg(.rsi, .rdx);
    try a.addRegReg(.rsi, .rdi);
    try a.testRegReg(.rsi, .rsi);
    try a.jcc(.le, pos_sub);
    try a.testRegReg(.rdx, .rdx);
    try a.jcc(.le, pos_shift_norm);
    // Normal, no shift: repr + (n << 52)
    try a.shlRegImm8(.rdi, 52);
    try a.addRegReg(.rax, .rdi);
    try a.movqXmmReg(cache.xmm0, .rax);
    try a.ret();

    try a.bindRawLabel(pos_sub);
    // Result is subnormal: (repr << n) | sign_bit
    try a.movRegReg(.rcx, .rdi);
    try a.shlRegCl(.rax);
    try a.orRegReg(.rax, .r8);
    try a.movqXmmReg(cache.xmm0, .rax);
    try a.ret();

    try a.bindRawLabel(pos_shift_norm);
    // Was subnormal, result is normal: ((n + exp) << 52) | ((repr << (1 - exp)) & mant_mask) | sign_bit
    try a.movRegImm32(.rcx, 1);
    try a.subRegReg(.rcx, .rdx);
    try a.shlRegCl(.rax);
    try a.movRegImm64(.r10, 0x000fffffffffffff);
    try a.andRegReg(.rax, .r10);
    try a.shlRegImm8(.rsi, 52);
    try a.orRegReg(.rax, .rsi);
    try a.orRegReg(.rax, .r8);
    try a.movqXmmReg(cache.xmm0, .rax);
    try a.ret();

    try a.bindRawLabel(pos_ovf);
    try a.movRegImm64(.rax, 0x7ff0000000000000);
    try a.orRegReg(.rax, .r8);
    try a.movqXmmReg(cache.xmm0, .rax);
    try a.ret();

    // n < 0
    try a.bindRawLabel(n_neg);
    try a.movRegReg(.rsi, .rdx);
    try a.negReg(.rsi); // -exponent
    try a.cmpRegReg(.rdi, .rsi);
    try a.jcc(.le, neg_underflow);
    // Exact normal result: repr - ((-n) << 52)
    try a.negReg(.rdi);
    try a.shlRegImm8(.rdi, 52);
    try a.subRegReg(.rax, .rdi);
    try a.movqXmmReg(cache.xmm0, .rax);
    try a.ret();

    try a.bindRawLabel(neg_underflow);
    // if n < -(52 + exponent) => +-0.0
    try a.movRegImm32Sx(.r10, -52);
    try a.subRegReg(.r10, .rdx);
    try a.cmpRegReg(.rdi, .r10);
    try a.jcc(.l, neg_zero);
    // shift = min(-n, -(exponent + n) + 1)
    try a.movRegReg(.rcx, .rdi);
    try a.negReg(.rcx); // -n
    try a.movRegImm32(.r10, 1);
    try a.subRegReg(.r10, .rdx);
    try a.subRegReg(.r10, .rdi); // 1 - exponent - n
    try a.cmpRegReg(.r10, .rcx);
    try a.cmovccRegReg(.l, .rcx, .r10); // shift in rcx (1..53)
    // exact_tie = (ctz(repr) == shift - 1)
    try a.bsfRegReg(.rsi, .rax); // ctz(repr), repr != 0
    try a.movRegReg(.r10, .rcx);
    try a.subRegImm32(.r10, 1); // shift - 1 (0..52)
    // result = repr & mant_mask
    try a.movRegImm64(.r9, 0x000fffffffffffff);
    try a.andRegReg(.rax, .r9);
    // if exponent > 0: result |= (1 << 52)
    try a.testRegReg(.rdx, .rdx);
    try a.jcc(.le, neg_no_imp);
    try a.movRegImm64(.r9, 0x0010000000000000);
    try a.orRegReg(.rax, .r9);
    try a.bindRawLabel(neg_no_imp);
    // result = (result >> (shift - 1))
    try a.movRegReg(.rcx, .r10);
    try a.shrRegCl(.rax);
    // result = (result + 1) >> 1
    try a.addRegImm32(.rax, 1);
    try a.shrRegImm8(.rax, 1);
    // if exact_tie: result &= ~1
    try a.cmpRegReg(.rsi, .r10);
    try a.jcc(.ne, neg_not_tie);
    try a.andRegImm32(.rax, -2);
    try a.bindRawLabel(neg_not_tie);
    try a.orRegReg(.rax, .r8);
    try a.movqXmmReg(cache.xmm0, .rax);
    try a.ret();

    try a.bindRawLabel(neg_zero);
    try a.movqXmmReg(cache.xmm0, .r8);
    try a.bindRawLabel(ret_x);
    try a.ret();
}

fn emitLogF64(a: *CheckedAsm, log_lbl: Label, log_tab_lbl: Label) !void {
    // Exact Zig 0.17 `compiler_rt/log.zig:log_f64` (0 ULP diff vs `fmath.logRuntime`).
    // Input: xmm0 = x. Output: xmm0 = log(x). Preserves rbx, rbp, r12..r15, xmm8..xmm11, xmm13..xmm15.
    try a.bindRawLabel(log_lbl);

    const k_one = try a.constF64(@bitCast(@as(f64, 1.0)));
    const k_m1 = try a.constF64(@bitCast(@as(f64, -1.0)));
    const k_p27 = try a.constF64(@bitCast(@as(f64, 0x1p27)));
    const k_p52 = try a.constF64(@bitCast(@as(f64, 0x1p52)));
    const k_ln2_hi = try a.constF64(@bitCast(@as(f64, 0x1.62e42fefa3800p-1)));
    const k_ln2_lo = try a.constF64(@bitCast(@as(f64, 0x1.ef35793c76730p-45)));

    const k_p1_0 = try a.constF64(@bitCast(@as(f64, -0x1p-1)));
    const k_p1_1 = try a.constF64(@bitCast(@as(f64, 0x1.5555555555577p-2)));
    const k_p1_2 = try a.constF64(@bitCast(@as(f64, -0x1.ffffffffffdcbp-3)));
    const k_p1_3 = try a.constF64(@bitCast(@as(f64, 0x1.999999995dd0cp-3)));
    const k_p1_4 = try a.constF64(@bitCast(@as(f64, -0x1.55555556745a7p-3)));
    const k_p1_5 = try a.constF64(@bitCast(@as(f64, 0x1.24924a344de3p-3)));
    const k_p1_6 = try a.constF64(@bitCast(@as(f64, -0x1.fffffa4423d65p-4)));
    const k_p1_7 = try a.constF64(@bitCast(@as(f64, 0x1.c7184282ad6cap-4)));
    const k_p1_8 = try a.constF64(@bitCast(@as(f64, -0x1.999eb43b068ffp-4)));
    const k_p1_9 = try a.constF64(@bitCast(@as(f64, 0x1.78182f7afd085p-4)));
    const k_p1_10 = try a.constF64(@bitCast(@as(f64, -0x1.5521375d145cdp-4)));

    const k_p0 = try a.constF64(@bitCast(@as(f64, -0x1.0000000000001p-1)));
    const k_p1 = try a.constF64(@bitCast(@as(f64, 0x1.555555551305bp-2)));
    const k_p2 = try a.constF64(@bitCast(@as(f64, -0x1.fffffffeb459p-3)));
    const k_p3 = try a.constF64(@bitCast(@as(f64, 0x1.999b324f10111p-3)));
    const k_p4 = try a.constF64(@bitCast(@as(f64, -0x1.55575e506c89fp-3)));

    const not_near_one = try a.label();
    const near_one_ret0 = try a.label();
    const special_top = try a.label();
    const normal_path = try a.label();
    const spec_zero = try a.label();
    const spec_inf = try a.label();
    const spec_nan = try a.label();

    try a.movqRegXmm(.rax, cache.xmm0); // ix: i64

    // if (LO <= ix and ix < HI)
    try a.movRegImm64(.rcx, @bitCast(@as(f64, 1.0 - 0x1p-4)));
    try a.cmpRegReg(.rax, .rcx);
    try a.jcc(.l, not_near_one);
    try a.movRegImm64(.rcx, @bitCast(@as(f64, 1.0 + 0x1.09p-4)));
    try a.cmpRegReg(.rax, .rcx);
    try a.jcc(.ge, not_near_one);

    // Near 1 path
    try a.movRegImm64(.rcx, @bitCast(@as(f64, 1.0)));
    try a.cmpRegReg(.rax, .rcx);
    try a.jcc(.e, near_one_ret0);

    // r = x - 1 (xmm1), r2 = r*r (xmm2), r3 = r*r2 (xmm3)
    try a.movapsRegReg(cache.xmm1, cache.xmm0);
    try a.movsdRegRip(cache.xmm4, k_one);
    try a.subsdRegReg(cache.xmm1, cache.xmm4);
    try a.movapsRegReg(cache.xmm2, cache.xmm1);
    try a.mulsdRegReg(cache.xmm2, cache.xmm1);
    try a.movapsRegReg(cache.xmm3, cache.xmm1);
    try a.mulsdRegReg(cache.xmm3, cache.xmm2);

    // t1 = poly1[7] + r*poly1[8] + r2*poly1[9] + r3*poly1[10] -> xmm4
    try a.movsdRegRip(cache.xmm4, k_p1_7);
    try a.movsdRegRip(cache.xmm5, k_p1_8);
    try a.mulsdRegReg(cache.xmm5, cache.xmm1);
    try a.addsdRegReg(cache.xmm4, cache.xmm5);
    try a.movsdRegRip(cache.xmm5, k_p1_9);
    try a.mulsdRegReg(cache.xmm5, cache.xmm2);
    try a.addsdRegReg(cache.xmm4, cache.xmm5);
    try a.movsdRegRip(cache.xmm5, k_p1_10);
    try a.mulsdRegReg(cache.xmm5, cache.xmm3);
    try a.addsdRegReg(cache.xmm4, cache.xmm5);

    // t2 = poly1[4] + r*poly1[5] + r2*poly1[6] + r3*t1 -> xmm4
    try a.mulsdRegReg(cache.xmm4, cache.xmm3);
    try a.movsdRegRip(cache.xmm6, k_p1_4);
    try a.movsdRegRip(cache.xmm5, k_p1_5);
    try a.mulsdRegReg(cache.xmm5, cache.xmm1);
    try a.addsdRegReg(cache.xmm6, cache.xmm5);
    try a.movsdRegRip(cache.xmm5, k_p1_6);
    try a.mulsdRegReg(cache.xmm5, cache.xmm2);
    try a.addsdRegReg(cache.xmm6, cache.xmm5);
    try a.addsdRegReg(cache.xmm4, cache.xmm6);

    // t3 = poly1[1] + r*poly1[2] + r2*poly1[3] + r3*t2 -> xmm4
    try a.mulsdRegReg(cache.xmm4, cache.xmm3);
    try a.movsdRegRip(cache.xmm6, k_p1_1);
    try a.movsdRegRip(cache.xmm5, k_p1_2);
    try a.mulsdRegReg(cache.xmm5, cache.xmm1);
    try a.addsdRegReg(cache.xmm6, cache.xmm5);
    try a.movsdRegRip(cache.xmm5, k_p1_3);
    try a.mulsdRegReg(cache.xmm5, cache.xmm2);
    try a.addsdRegReg(cache.xmm6, cache.xmm5);
    try a.addsdRegReg(cache.xmm4, cache.xmm6);
    // y = r3 * t3 -> xmm4
    try a.mulsdRegReg(cache.xmm4, cache.xmm3);

    // w = r * 0x1p27; rhi = r + w - w; rlo = r - rhi
    try a.movapsRegReg(cache.xmm5, cache.xmm1);
    try a.movsdRegRip(cache.xmm6, k_p27);
    try a.mulsdRegReg(cache.xmm5, cache.xmm6); // w
    try a.movapsRegReg(cache.xmm6, cache.xmm1);
    try a.addsdRegReg(cache.xmm6, cache.xmm5);
    try a.subsdRegReg(cache.xmm6, cache.xmm5); // rhi
    try a.movapsRegReg(cache.xmm7, cache.xmm1);
    try a.subsdRegReg(cache.xmm7, cache.xmm6); // rlo
    // w = rhi * rhi * poly1[0] -> xmm5
    try a.movapsRegReg(cache.xmm5, cache.xmm6);
    try a.mulsdRegReg(cache.xmm5, cache.xmm6);
    try a.movsdRegRip(cache.xmm12, k_p1_0);
    try a.mulsdRegReg(cache.xmm5, cache.xmm12);
    // hi = r + w -> xmm2
    try a.movapsRegReg(cache.xmm2, cache.xmm1);
    try a.addsdRegReg(cache.xmm2, cache.xmm5);
    // lo = (r - hi + w) + poly1[0] * rlo * (rhi + r) -> xmm3
    try a.movapsRegReg(cache.xmm3, cache.xmm1);
    try a.subsdRegReg(cache.xmm3, cache.xmm2);
    try a.addsdRegReg(cache.xmm3, cache.xmm5);
    try a.mulsdRegReg(cache.xmm12, cache.xmm7); // poly1[0] * rlo
    try a.addsdRegReg(cache.xmm6, cache.xmm1); // rhi + r
    try a.mulsdRegReg(cache.xmm12, cache.xmm6);
    try a.addsdRegReg(cache.xmm3, cache.xmm12);
    // return (y + lo) + hi
    try a.addsdRegReg(cache.xmm4, cache.xmm3);
    try a.addsdRegReg(cache.xmm4, cache.xmm2);
    try a.movapsRegReg(cache.xmm0, cache.xmm4);
    try a.ret();

    try a.bindRawLabel(near_one_ret0);
    try a.xorpdRegReg(cache.xmm0, cache.xmm0);
    try a.ret();

    // Check top = (u64)ix >> 48
    try a.bindRawLabel(not_near_one);
    try a.movRegReg(.rcx, .rax);
    try a.shrRegImm8(.rcx, 48);
    try a.cmpRegImm32(.rcx, 0x0010);
    try a.jcc(.b, special_top);
    try a.cmpRegImm32(.rcx, 0x7ff0);
    try a.jcc(.ae, special_top);
    try a.jmp(normal_path);

    try a.bindRawLabel(special_top);
    // if (ix << 1 == 0) => -1 / (x * x)
    try a.movRegReg(.rdx, .rax);
    try a.shlRegImm8(.rdx, 1);
    try a.testRegReg(.rdx, .rdx);
    try a.jcc(.e, spec_zero);
    // if (ix == +inf) => return x
    try a.movRegImm64(.rdx, 0x7ff0000000000000);
    try a.cmpRegReg(.rax, .rdx);
    try a.jcc(.e, spec_inf);
    // if (top & 0x8000 != 0 or top & 0x7ff0 == 0x7ff0) => (x - x) / 0.0
    try a.testRegImm32(.rcx, 0x8000);
    try a.jcc(.ne, spec_nan);
    try a.movRegReg(.rdx, .rcx);
    try a.andRegImm32(.rdx, 0x7ff0);
    try a.cmpRegImm32(.rdx, 0x7ff0);
    try a.jcc(.e, spec_nan);
    // Positive subnormal: ix = bitcast(x * 0x1p52) - (52 << 52)
    try a.movsdRegRip(cache.xmm1, k_p52);
    try a.mulsdRegReg(cache.xmm0, cache.xmm1);
    try a.movqRegXmm(.rax, cache.xmm0);
    try a.movRegImm64(.rdx, 52 << 52);
    try a.subRegReg(.rax, .rdx);
    try a.jmp(normal_path);

    try a.bindRawLabel(spec_zero);
    try a.mulsdRegReg(cache.xmm0, cache.xmm0);
    try a.movsdRegRip(cache.xmm1, k_m1);
    try a.divsdRegReg(cache.xmm1, cache.xmm0);
    try a.movapsRegReg(cache.xmm0, cache.xmm1);
    try a.ret();

    try a.bindRawLabel(spec_inf);
    try a.ret();

    try a.bindRawLabel(spec_nan);
    try a.subsdRegReg(cache.xmm0, cache.xmm0);
    try a.xorpdRegReg(cache.xmm1, cache.xmm1);
    try a.divsdRegReg(cache.xmm0, cache.xmm1);
    try a.ret();

    // Normal path: tmp = ix - 0x3fe6000000000000
    try a.bindRawLabel(normal_path);
    try a.movRegImm64(.rcx, 0x3fe6000000000000);
    try a.movRegReg(.rdx, .rax);
    try a.subRegReg(.rdx, .rcx); // tmp
    try a.movRegReg(.rcx, .rdx);
    try a.sarRegImm8(.rcx, 52); // k (signed i12 sign-extended)
    try a.shrRegImm8(.rdx, 45);
    try a.andRegImm32(.rdx, 127); // i (0..127)
    try a.movRegReg(.rsi, .rcx);
    try a.shlRegImm8(.rsi, 52);
    try a.subRegReg(.rax, .rsi); // iz = ix - (k << 52)
    try a.movqXmmReg(cache.xmm0, .rax); // z

    // rdi = &zig_log_tab[i] (stride 32: [0]=invc, [8]=logc, [16]=chi, [24]=clo)
    try a.leaRip(.rdi, log_tab_lbl);
    try a.shlRegImm8(.rdx, 5);
    try a.addRegReg(.rdi, .rdx);

    // r = (z - chi - clo) * invc -> xmm1
    try a.movapsRegReg(cache.xmm1, cache.xmm0);
    try a.movsdRegMem(cache.xmm2, .rdi, 16); // chi
    try a.subsdRegReg(cache.xmm1, cache.xmm2);
    try a.movsdRegMem(cache.xmm2, .rdi, 24); // clo
    try a.subsdRegReg(cache.xmm1, cache.xmm2);
    try a.movsdRegMem(cache.xmm2, .rdi, 0); // invc
    try a.mulsdRegReg(cache.xmm1, cache.xmm2);

    // kd = (f64)k -> xmm2
    try a.cvtsi2sdRegReg(cache.xmm2, .rcx);
    // w = kd * ln2_hi + logc -> xmm3
    try a.movapsRegReg(cache.xmm3, cache.xmm2);
    try a.movsdRegRip(cache.xmm4, k_ln2_hi);
    try a.mulsdRegReg(cache.xmm3, cache.xmm4);
    try a.movsdRegMem(cache.xmm4, .rdi, 8); // logc
    try a.addsdRegReg(cache.xmm3, cache.xmm4);
    // hi = w + r -> xmm4
    try a.movapsRegReg(cache.xmm4, cache.xmm3);
    try a.addsdRegReg(cache.xmm4, cache.xmm1);
    // lo = w - hi + r + kd * ln2_lo -> xmm5
    try a.movapsRegReg(cache.xmm5, cache.xmm3);
    try a.subsdRegReg(cache.xmm5, cache.xmm4);
    try a.addsdRegReg(cache.xmm5, cache.xmm1);
    try a.movsdRegRip(cache.xmm6, k_ln2_lo);
    try a.mulsdRegReg(cache.xmm6, cache.xmm2);
    try a.addsdRegReg(cache.xmm5, cache.xmm6);

    // r2 = r * r -> xmm6
    try a.movapsRegReg(cache.xmm6, cache.xmm1);
    try a.mulsdRegReg(cache.xmm6, cache.xmm1);

    // y = lo + r2 * poly[0] + (r * r2) * (poly[1] + r * poly[2] + r2 * (poly[3] + r * poly[4])) + hi
    try a.movsdRegRip(cache.xmm7, k_p0);
    try a.mulsdRegReg(cache.xmm7, cache.xmm6);
    try a.addsdRegReg(cache.xmm5, cache.xmm7); // lo + r2 * poly[0]

    try a.movsdRegRip(cache.xmm7, k_p4);
    try a.mulsdRegReg(cache.xmm7, cache.xmm1);
    try a.movsdRegRip(cache.xmm12, k_p3);
    try a.addsdRegReg(cache.xmm7, cache.xmm12);
    try a.mulsdRegReg(cache.xmm7, cache.xmm6); // r2 * (poly[3] + r*poly[4])

    try a.movsdRegRip(cache.xmm12, k_p2);
    try a.mulsdRegReg(cache.xmm12, cache.xmm1);
    try a.movsdRegRip(cache.xmm2, k_p1);
    try a.addsdRegReg(cache.xmm12, cache.xmm2); // poly[1] + r*poly[2]
    try a.addsdRegReg(cache.xmm12, cache.xmm7);

    try a.movapsRegReg(cache.xmm7, cache.xmm1);
    try a.mulsdRegReg(cache.xmm7, cache.xmm6); // r * r2
    try a.mulsdRegReg(cache.xmm7, cache.xmm12);

    try a.addsdRegReg(cache.xmm5, cache.xmm7);
    try a.addsdRegReg(cache.xmm5, cache.xmm4);
    try a.movapsRegReg(cache.xmm0, cache.xmm5);
    try a.ret();
}

fn emitExpF64(a: *CheckedAsm, exp_lbl: Label, ldexp_lbl: Label) !void {
    // Exact Zig 0.17 `compiler_rt/exp.zig:exp_f64` (0 ULP diff vs `fmath.expRuntime`).
    // Input: xmm0 = x. Output: xmm0 = exp(x). Preserves rbx, rbp, r12..r15, xmm10..xmm15.
    try a.bindRawLabel(exp_lbl);

    const k_half_pos = try a.constF64(@bitCast(@as(f64, 0.5)));
    const k_half_neg = try a.constF64(@bitCast(@as(f64, -0.5)));
    const k_ln2hi = try a.constF64(@bitCast(@as(f64, 6.93147180369123816490e-01)));
    const k_ln2lo = try a.constF64(@bitCast(@as(f64, 1.90821492927058770002e-10)));
    const k_invln2 = try a.constF64(@bitCast(@as(f64, 1.44269504088896338700e+00)));
    const k_p1 = try a.constF64(@bitCast(@as(f64, 1.66666666666666019037e-01)));
    const k_p2 = try a.constF64(@bitCast(@as(f64, -2.77777777770155933842e-03)));
    const k_p3 = try a.constF64(@bitCast(@as(f64, 6.61375632143793436117e-05)));
    const k_p4 = try a.constF64(@bitCast(@as(f64, -1.65339022054652515390e-06)));
    const k_p5 = try a.constF64(@bitCast(@as(f64, 4.13813679705723846039e-08)));
    const k_ovf_hi = try a.constF64(@bitCast(@as(f64, 709.782712893383973096)));
    const k_unf_lo = try a.constF64(@bitCast(@as(f64, -745.13321910194110842)));
    const k_p1023 = try a.constF64(@bitCast(@as(f64, 0x1p1023)));
    const k_one = try a.constF64(@bitCast(@as(f64, 1.0)));
    const k_two = try a.constF64(@bitCast(@as(f64, 2.0)));

    const ret_x = try a.label();
    const not_huge = try a.label();
    const do_ovf = try a.label();
    const do_zero = try a.label();
    const small_chk = try a.label();
    const tiny_x = try a.label();
    const k_from_sign = try a.label();
    const k_have = try a.label();
    const poly_eval = try a.label();
    const half_is_pos = try a.label();

    try a.ucomisdRegReg(cache.xmm0, cache.xmm0);
    try a.jcc(.p, ret_x); // NaN

    try a.movqRegXmm(.rax, cache.xmm0);
    try a.shrRegImm8(.rax, 32); // hx_signed
    try a.movRegReg(.rdx, .rax);
    try a.shrRegImm8(.rdx, 31); // sign = 0 or 1
    try a.andRegImm32(.rax, 0x7fffffff); // hx

    // if (hx >= 0x4086232B)
    try a.cmpRegImm32(.rax, 0x4086232B);
    try a.jcc(.b, not_huge);
    try a.cmpRegImm32(.rax, 0x7ff00000);
    try a.jcc(.a, ret_x);
    try a.ucomisdRegRip(cache.xmm0, k_ovf_hi);
    try a.jcc(.a, do_ovf);
    try a.ucomisdRegRip(cache.xmm0, k_unf_lo);
    try a.jcc(.b, do_zero);
    try a.jmp(not_huge);

    try a.bindRawLabel(do_ovf);
    try a.movsdRegRip(cache.xmm1, k_p1023);
    try a.mulsdRegReg(cache.xmm0, cache.xmm1);
    try a.ret();

    try a.bindRawLabel(do_zero);
    try a.xorpdRegReg(cache.xmm0, cache.xmm0);
    try a.ret();

    try a.bindRawLabel(not_huge);
    // if (hx > 0x3FD62E42)
    try a.cmpRegImm32(.rax, 0x3FD62E42);
    try a.jcc(.be, small_chk);
    // if (hx > 0x3FF0A2B2)
    try a.cmpRegImm32(.rax, 0x3FF0A2B2);
    try a.jcc(.be, k_from_sign);
    try a.movsdRegRip(cache.xmm1, k_invln2);
    try a.mulsdRegReg(cache.xmm1, cache.xmm0);
    try a.movsdRegRip(cache.xmm2, k_half_pos);
    try a.testRegReg(.rdx, .rdx);
    try a.jcc(.e, half_is_pos);
    try a.movsdRegRip(cache.xmm2, k_half_neg);
    try a.bindRawLabel(half_is_pos);
    try a.addsdRegReg(cache.xmm1, cache.xmm2);
    try a.cvttsd2siRegReg(.rdi, cache.xmm1); // k
    try a.jmp(k_have);

    try a.bindRawLabel(k_from_sign);
    // k = 1 - 2 * sign
    try a.movRegImm32(.rdi, 1);
    try a.subRegReg(.rdi, .rdx);
    try a.subRegReg(.rdi, .rdx);

    try a.bindRawLabel(k_have);
    try a.cvtsi2sdRegReg(cache.xmm1, .rdi); // dk
    try a.movsdRegRip(cache.xmm2, k_ln2hi);
    try a.mulsdRegReg(cache.xmm2, cache.xmm1);
    try a.movapsRegReg(cache.xmm4, cache.xmm0);
    try a.subsdRegReg(cache.xmm4, cache.xmm2); // hi = x - dk * ln2hi -> xmm4
    try a.movsdRegRip(cache.xmm5, k_ln2lo);
    try a.mulsdRegReg(cache.xmm5, cache.xmm1); // lo = dk * ln2lo -> xmm5
    try a.movapsRegReg(cache.xmm0, cache.xmm4);
    try a.subsdRegReg(cache.xmm0, cache.xmm5); // x = hi - lo
    try a.jmp(poly_eval);

    try a.bindRawLabel(small_chk);
    try a.cmpRegImm32(.rax, 0x3E300000);
    try a.jcc(.be, tiny_x);
    try a.xorRegReg(.rdi, .rdi); // k = 0
    try a.movapsRegReg(cache.xmm4, cache.xmm0); // hi = x
    try a.xorpdRegReg(cache.xmm5, cache.xmm5); // lo = 0
    try a.jmp(poly_eval);

    try a.bindRawLabel(tiny_x);
    try a.movsdRegRip(cache.xmm1, k_one);
    try a.addsdRegReg(cache.xmm0, cache.xmm1);
    try a.ret();

    try a.bindRawLabel(poly_eval);
    // xx = x * x -> xmm1
    try a.movapsRegReg(cache.xmm1, cache.xmm0);
    try a.mulsdRegReg(cache.xmm1, cache.xmm0);
    // P1 + xx*(P2 + xx*(P3 + xx*(P4 + xx*P5))) -> xmm2
    try a.movsdRegRip(cache.xmm2, k_p5);
    try a.mulsdRegReg(cache.xmm2, cache.xmm1);
    try a.movsdRegRip(cache.xmm3, k_p4);
    try a.addsdRegReg(cache.xmm2, cache.xmm3);
    try a.mulsdRegReg(cache.xmm2, cache.xmm1);
    try a.movsdRegRip(cache.xmm3, k_p3);
    try a.addsdRegReg(cache.xmm2, cache.xmm3);
    try a.mulsdRegReg(cache.xmm2, cache.xmm1);
    try a.movsdRegRip(cache.xmm3, k_p2);
    try a.addsdRegReg(cache.xmm2, cache.xmm3);
    try a.mulsdRegReg(cache.xmm2, cache.xmm1);
    try a.movsdRegRip(cache.xmm3, k_p1);
    try a.addsdRegReg(cache.xmm2, cache.xmm3);
    // c = x - xx * poly -> xmm2
    try a.mulsdRegReg(cache.xmm2, cache.xmm1);
    try a.movapsRegReg(cache.xmm3, cache.xmm0);
    try a.subsdRegReg(cache.xmm3, cache.xmm2); // c in xmm3
    // y = 1 + (x * c / (2 - c) - lo + hi)
    try a.mulsdRegReg(cache.xmm0, cache.xmm3); // x * c
    try a.movsdRegRip(cache.xmm2, k_two);
    try a.subsdRegReg(cache.xmm2, cache.xmm3); // 2 - c
    try a.divsdRegReg(cache.xmm0, cache.xmm2);
    try a.subsdRegReg(cache.xmm0, cache.xmm5); // - lo
    try a.addsdRegReg(cache.xmm0, cache.xmm4); // + hi
    try a.movsdRegRip(cache.xmm2, k_one);
    try a.addsdRegReg(cache.xmm0, cache.xmm2); // 1 + ... (always in [0.7, 1.42], exp 1022..1023)
    try a.testRegReg(.rdi, .rdi);
    try a.jcc(.e, ret_x);
    // Exact 0-ULP inline normal ldexp(y, k) when -1000 <= k <= 1000 (skips ldexp_lbl call).
    try a.movRegReg(.rax, .rdi);
    try a.addRegImm32(.rax, 1000);
    try a.cmpRegImm32(.rax, 2000);
    try a.jcc(.a, ldexp_lbl);
    try a.movqRegXmm(.rax, cache.xmm0);
    try a.shlRegImm8(.rdi, 52);
    try a.addRegReg(.rax, .rdi);
    try a.movqXmmReg(cache.xmm0, .rax);

    try a.bindRawLabel(ret_x);
    try a.ret();
}

fn emitPowF64(a: *CheckedAsm, rtl: *const RtLabels, log_lbl: Label, exp_lbl: Label, ldexp_lbl: Label) !void {
    // Exact Zig 0.17 `std.math.pow(f64, x, y)` (0 ULP diff vs `src/fmath.zig:powRuntime`).
    // Keeps G6/G7 fast paths: integer square-and-multiply, `sqrtsd` for +-0.5, zero x87/libm.
    // Input: xmm0 = x, xmm1 = y. Output: xmm0 = pow(x, y).
    try a.bindRawLabel(rtl.pow_f64);

    const k_one = try a.constF64(@bitCast(@as(f64, 1.0)));
    const k_neg_one = try a.constF64(@bitCast(@as(f64, -1.0)));
    const k_half = try a.constF64(@bitCast(@as(f64, 0.5)));
    const k_neg_half = try a.constF64(@bitCast(@as(f64, -0.5)));
    const k_inf = try a.constF64(@bitCast(@as(u64, 0x7ff0000000000000)));
    const k_qnan = try a.constF64(@bitCast(@as(u64, 0x7ff8000000000000)));
    const k_p53 = try a.constF64(@bitCast(@as(f64, 0x1p53)));
    const k_p63 = try a.constF64(@bitCast(@as(f64, 0x1p63)));
    const k_abs_mask: i64 = 0x7fffffffffffffff;
    const k_inf_bits: i64 = 0x7ff0000000000000;

    const ret_one = try a.label();
    const ret_nan = try a.label();
    const ret_x = try a.label();
    const ret_zero = try a.label();
    const ret_inf = try a.label();
    const done = try a.label();
    const x_is_zero = try a.label();
    const y_is_inf = try a.label();
    const x_is_inf = try a.label();
    const do_sqrt = try a.label();
    const do_rsqrt = try a.label();
    const huge_yi = try a.label();
    const no_yf = try a.label();
    const yf_le_half = try a.label();
    const fast_yi_nz = try a.label();
    const fast_yi_is_1 = try a.label();
    const fast_yi_no_yf = try a.label();
    const fast_check_neg_y = try a.label();
    const general_pow = try a.label();
    const frexp_normal = try a.label();
    const sq_loop = try a.label();
    const sq_skip_mul = try a.label();
    const sq_ge_half = try a.label();
    const sq_done = try a.label();
    const y_nonneg = try a.label();

    // 1. if (y == 0 or x == 1) return 1
    try a.xorpdRegReg(cache.xmm2, cache.xmm2);
    try a.ucomisdRegReg(cache.xmm1, cache.xmm2);
    const y_nz = try a.label();
    try a.jcc(.p, y_nz);
    try a.jcc(.e, ret_one);
    try a.bindRawLabel(y_nz);
    try a.ucomisdRegRip(cache.xmm0, k_one);
    const x_not1 = try a.label();
    try a.jcc(.p, x_not1);
    try a.jcc(.e, ret_one);
    try a.bindRawLabel(x_not1);

    // 2. if (isNan(x) or isNan(y)) return nan
    try a.ucomisdRegReg(cache.xmm0, cache.xmm0);
    try a.jcc(.p, ret_nan);
    try a.ucomisdRegReg(cache.xmm1, cache.xmm1);
    try a.jcc(.p, ret_nan);

    // 3. if (y == 1) return x
    try a.ucomisdRegRip(cache.xmm1, k_one);
    try a.jcc(.e, ret_x);

    // 4. if (x == 0)
    try a.ucomisdRegReg(cache.xmm0, cache.xmm2);
    try a.jcc(.e, x_is_zero);

    // 5. if (isInf(y))
    try a.movqRegXmm(.rcx, cache.xmm1);
    try a.movRegImm64(.rsi, k_abs_mask);
    try a.movRegReg(.rdx, .rcx);
    try a.andRegReg(.rdx, .rsi); // |y| bits
    try a.movRegImm64(.rdi, k_inf_bits);
    try a.cmpRegReg(.rdx, .rdi);
    try a.jcc(.e, y_is_inf);

    // 6. if (isInf(x))
    try a.movqRegXmm(.rax, cache.xmm0);
    try a.movRegReg(.r8, .rax);
    try a.andRegReg(.r8, .rsi); // |x| bits
    try a.cmpRegReg(.r8, .rdi);
    try a.jcc(.e, x_is_inf);

    // 7. if (y == 0.5) return sqrt(x); if (y == -0.5) return 1 / sqrt(x)
    try a.ucomisdRegRip(cache.xmm1, k_half);
    try a.jcc(.e, do_sqrt);
    try a.ucomisdRegRip(cache.xmm1, k_neg_half);
    try a.jcc(.e, do_rsqrt);

    // 8. r1 = modf(|y|): yi = trunc(|y|) in xmm3, yf = |y| - yi in xmm4
    try a.movqXmmReg(cache.xmm2, .rdx); // |y|
    try a.roundsdRegReg(cache.xmm3, cache.xmm2, 11); // trunc(|y|) = yi
    try a.movapsRegReg(cache.xmm4, cache.xmm2);
    try a.subsdRegReg(cache.xmm4, cache.xmm3); // yf = |y| - yi

    // if (yf != 0 and x < 0) return nan
    try a.xorpdRegReg(cache.xmm5, cache.xmm5);
    try a.ucomisdRegReg(cache.xmm4, cache.xmm5);
    const yf_zero_chk = try a.label();
    try a.jcc(.e, yf_zero_chk);
    try a.ucomisdRegReg(cache.xmm0, cache.xmm5);
    try a.jcc(.b, ret_nan);
    try a.bindRawLabel(yf_zero_chk);

    // if (yi >= 2^63) return exp(y * log(|x|))
    try a.ucomisdRegRip(cache.xmm3, k_p63);
    try a.jcc(.ae, huge_yi);

    // Normalize: if (yf > 0.5) { yf -= 1.0; yi += 1.0; } (never overflows yi since yf == 0 for |y| >= 2^52)
    try a.ucomisdRegRip(cache.xmm4, k_half);
    try a.jcc(.be, yf_le_half);
    try a.movsdRegRip(cache.xmm5, k_one);
    try a.subsdRegReg(cache.xmm4, cache.xmm5);
    try a.addsdRegReg(cache.xmm3, cache.xmm5);
    try a.bindRawLabel(yf_le_half);

    // Integer yi in rcx (0..2^63-1)
    try a.cvttsd2siRegReg(.rcx, cache.xmm3);

    // Fast path A (yi == 0, i.e. 0 < |y| <= 0.5, x > 0): 0-ULP exact, zero pushes/stack/frexp/sq_loop/ldexp!
    try a.testRegReg(.rcx, .rcx);
    try a.jcc(.ne, fast_yi_nz);
    try a.movapsRegReg(cache.xmm14, cache.xmm1); // save y
    try a.movapsRegReg(cache.xmm15, cache.xmm4); // save yf
    try a.callLabel(log_lbl); // xmm0 = log(x)
    try a.mulsdRegReg(cache.xmm0, cache.xmm15); // yf * log(x)
    try a.callLabel(exp_lbl); // xmm0 = exp(yf * log(x))
    try a.jmp(fast_check_neg_y);

    // Fast path B/C (1 <= yi <= 16, |x| exponent in [0x3c3, 0x43b], i.e. |x| in [2^-60, 2^60)):
    // Every intermediate base^(2^k), a1*x^yi, and 1/(a1*x^yi) is guaranteed strictly normal with zero
    // overflow/underflow/subnormal rounding. Running the EXACT same binary-exponentiation mul order
    // starting from `a1 = (yf != 0) ? exp(yf * log(x)) : 1.0` guarantees 0-ULP bit-identity with
    // `general_pow` (`frexp+sq_loop+ldexp`) with ZERO stack pushes, ZERO stack frame, ZERO frexp/ldexp!
    try a.bindRawLabel(fast_yi_nz);
    try a.cmpRegImm32(.rcx, 16);
    try a.jcc(.a, general_pow);
    try a.movRegReg(.rax, .r8); // |x| bits from step 6
    try a.shrRegImm8(.rax, 52);
    try a.subRegImm32(.rax, 0x3c3);
    try a.cmpRegImm32(.rax, 0x78);
    try a.jcc(.a, general_pow);
    try a.movapsRegReg(cache.xmm13, cache.xmm0); // save base x (preserved by log_lbl & exp_lbl!)
    try a.movapsRegReg(cache.xmm14, cache.xmm1); // save y
    try a.movapsRegReg(cache.xmm15, cache.xmm4); // save yf
    try a.xorpdRegReg(cache.xmm5, cache.xmm5);
    try a.ucomisdRegReg(cache.xmm15, cache.xmm5);
    try a.jcc(.e, fast_yi_no_yf);
    try a.movMemReg(.r12, Ctx.SCRATCH_3, .rcx); // preserve yi across log_lbl & exp_lbl (log clobbers xmm12!)
    try a.callLabel(log_lbl); // xmm0 = log(x)
    try a.mulsdRegReg(cache.xmm0, cache.xmm15); // yf * log(x)
    try a.callLabel(exp_lbl); // xmm0 = a1 = exp(yf * log(x))
    try a.movRegMem(.rcx, .r12, Ctx.SCRATCH_3); // restore yi
    try a.jmp(fast_yi_is_1);
    try a.bindRawLabel(fast_yi_no_yf);
    try a.movsdRegRip(cache.xmm0, k_one); // a1 = 1.0
    try a.bindRawLabel(fast_yi_is_1);
    const fast_sq_loop = try a.label();
    const fast_sq_skip = try a.label();
    try a.bindRawLabel(fast_sq_loop);
    try a.testRegImm32(.rcx, 1);
    try a.jcc(.e, fast_sq_skip);
    try a.mulsdRegReg(cache.xmm0, cache.xmm13);
    try a.bindRawLabel(fast_sq_skip);
    try a.shrRegImm8(.rcx, 1);
    try a.jcc(.e, fast_check_neg_y);
    try a.mulsdRegReg(cache.xmm13, cache.xmm13);
    try a.jmp(fast_sq_loop);
    try a.bindRawLabel(fast_check_neg_y);
    try a.xorpdRegReg(cache.xmm4, cache.xmm4);
    try a.ucomisdRegReg(cache.xmm14, cache.xmm4);
    try a.jcc(.ae, done);
    try a.movsdRegRip(cache.xmm4, k_one);
    try a.divsdRegReg(cache.xmm4, cache.xmm0);
    try a.movapsRegReg(cache.xmm0, cache.xmm4);
    try a.ret();

    // General path (yi >= 3 or subnormal/extreme |x|): allocate callee-saved frame only here.
    try a.bindRawLabel(general_pow);
    try a.push(.r13);
    try a.push(.r14);
    try a.push(.r15);
    try a.subRegImm32(.rsp, 32); // [rsp+0]=x, [rsp+8]=y (16-byte aligned!)
    try a.movRegReg(.r14, .rcx); // yi_i
    try a.movsdMemReg(.rsp, 0, cache.xmm0);
    try a.movsdMemReg(.rsp, 8, cache.xmm1);
    try a.movsdRegRip(cache.xmm14, k_one);
    try a.xorRegReg(.r15, .r15);

    // if (yf != 0): a1 = exp(yf * log(x))
    try a.xorpdRegReg(cache.xmm5, cache.xmm5);
    try a.ucomisdRegReg(cache.xmm4, cache.xmm5);
    try a.jcc(.e, no_yf);
    try a.movapsRegReg(cache.xmm15, cache.xmm4); // save yf in xmm15 (preserved by log/exp)
    try a.callLabel(log_lbl); // xmm0 = log(x)
    try a.mulsdRegReg(cache.xmm0, cache.xmm15); // yf * log(x)
    try a.callLabel(exp_lbl); // xmm0 = exp(yf * log(x))
    try a.movapsRegReg(cache.xmm14, cache.xmm0); // a1 = xmm0
    try a.movsdRegMem(cache.xmm0, .rsp, 0); // restore x

    try a.bindRawLabel(no_yf);
    // frexp(x): finite nonzero x -> x1 in xmm2 ([0.5, 1) signed), xe in r13
    try a.movqRegXmm(.rax, cache.xmm0);
    try a.movRegReg(.rcx, .rax);
    try a.shrRegImm8(.rcx, 52);
    try a.andRegImm32(.rcx, 0x7ff);
    try a.testRegReg(.rcx, .rcx);
    try a.jcc(.ne, frexp_normal);
    // Subnormal x: m = rax & mant_mask, pos = bsr(m), shift = 52 - pos, exp = pos - 1073
    try a.movRegImm64(.r8, @bitCast(@as(u64, 0x8000000000000000)));
    try a.andRegReg(.r8, .rax);
    try a.movRegImm64(.rsi, 0x000fffffffffffff);
    try a.andRegReg(.rax, .rsi); // m != 0
    try a.bsrRegReg(.rdx, .rax); // pos in 0..51
    try a.movRegReg(.r13, .rdx);
    try a.subRegImm32(.r13, 1073); // xe = pos - 1073
    try a.movRegImm32(.rcx, 52);
    try a.subRegReg(.rcx, .rdx); // shift = 52 - pos
    try a.shlRegCl(.rax);
    try a.andRegReg(.rax, .rsi);
    try a.movRegImm64(.rdx, 1022 << 52);
    try a.orRegReg(.rax, .rdx);
    try a.orRegReg(.rax, .r8);
    try a.movqXmmReg(cache.xmm2, .rax); // x1
    const frexp_done = try a.label();
    try a.jmp(frexp_done);

    try a.bindRawLabel(frexp_normal);
    try a.movRegReg(.r13, .rcx);
    try a.subRegImm32(.r13, 1022); // xe = e - 1022
    try a.movRegImm64(.rdx, @bitCast(@as(u64, 0x800fffffffffffff)));
    try a.andRegReg(.rax, .rdx);
    try a.movRegImm64(.rdx, 1022 << 52);
    try a.orRegReg(.rax, .rdx);
    try a.movqXmmReg(cache.xmm2, .rax); // x1
    try a.bindRawLabel(frexp_done);

    try a.movsdRegRip(cache.xmm5, k_half);

    try a.bindRawLabel(sq_loop);
    try a.testRegReg(.r14, .r14);
    try a.jcc(.e, sq_done);
    // if (xe < -4096 or xe > 4096) { ae += xe; break; }
    try a.cmpRegImm32(.r13, -4096);
    const sq_ovf_break = try a.label();
    try a.jcc(.l, sq_ovf_break);
    try a.cmpRegImm32(.r13, 4096);
    try a.jcc(.g, sq_ovf_break);
    // if (i & 1 == 1) { a1 *= x1; ae += xe; }
    try a.testRegImm32(.r14, 1);
    try a.jcc(.e, sq_skip_mul);
    try a.mulsdRegReg(cache.xmm14, cache.xmm2);
    try a.addRegReg(.r15, .r13);
    try a.bindRawLabel(sq_skip_mul);
    // x1 *= x1; xe <<= 1;
    try a.mulsdRegReg(cache.xmm2, cache.xmm2);
    try a.shlRegImm8(.r13, 1);
    // if (x1 < 0.5) { x1 += x1; xe -= 1; }
    try a.ucomisdRegReg(cache.xmm2, cache.xmm5);
    try a.jcc(.ae, sq_ge_half);
    try a.addsdRegReg(cache.xmm2, cache.xmm2);
    try a.subRegImm32(.r13, 1);
    try a.bindRawLabel(sq_ge_half);
    try a.sarRegImm8(.r14, 1);
    try a.jmp(sq_loop);

    try a.bindRawLabel(sq_ovf_break);
    try a.addRegReg(.r15, .r13);

    try a.bindRawLabel(sq_done);
    // if (y < 0) { a1 = 1 / a1; ae = -ae; }
    try a.movsdRegMem(cache.xmm1, .rsp, 8);
    try a.xorpdRegReg(cache.xmm4, cache.xmm4);
    try a.ucomisdRegReg(cache.xmm1, cache.xmm4);
    try a.jcc(.ae, y_nonneg);
    try a.movsdRegRip(cache.xmm4, k_one);
    try a.divsdRegReg(cache.xmm4, cache.xmm14);
    try a.movapsRegReg(cache.xmm14, cache.xmm4);
    try a.negReg(.r15);
    try a.bindRawLabel(y_nonneg);

    try a.movapsRegReg(cache.xmm0, cache.xmm14);
    try a.movRegReg(.rdi, .r15);
    try a.callLabel(ldexp_lbl);
    try a.addRegImm32(.rsp, 32);
    try a.pop(.r15);
    try a.pop(.r14);
    try a.pop(.r13);
    try a.ret();

    // yi >= 2^63: return exp(y * log(|x|))
    try a.bindRawLabel(huge_yi);
    try a.movapsRegReg(cache.xmm15, cache.xmm1); // save y
    try a.movqXmmReg(cache.xmm0, .r8); // |x|
    try a.callLabel(log_lbl);
    try a.mulsdRegReg(cache.xmm0, cache.xmm15);
    try a.callLabel(exp_lbl);
    try a.jmp(done);

    // Special: y == 0.5 / -0.5
    try a.bindRawLabel(do_sqrt);
    try a.sqrtsdRegReg(cache.xmm0, cache.xmm0);
    try a.jmp(done);

    try a.bindRawLabel(do_rsqrt);
    try a.sqrtsdRegReg(cache.xmm1, cache.xmm0);
    try a.movsdRegRip(cache.xmm0, k_one);
    try a.divsdRegReg(cache.xmm0, cache.xmm1);
    try a.jmp(done);

    // Special: x == +-0.0
    try a.bindRawLabel(x_is_zero);
    // Compute isOddInteger(y) in rax (0 or 1)
    try a.movqRegXmm(.rcx, cache.xmm1);
    try a.movRegImm64(.rsi, k_abs_mask);
    try a.andRegReg(.rcx, .rsi);
    try a.movqXmmReg(cache.xmm3, .rcx); // |y|
    try a.xorRegReg(.rax, .rax);
    const odd_done = try a.label();
    try a.ucomisdRegRip(cache.xmm3, k_p53);
    try a.jcc(.ae, odd_done);
    try a.roundsdRegReg(cache.xmm4, cache.xmm1, 11); // trunc(y)
    try a.ucomisdRegReg(cache.xmm1, cache.xmm4);
    try a.jcc(.ne, odd_done);
    try a.cvttsd2siRegReg(.rax, cache.xmm4);
    try a.andRegImm32(.rax, 1);
    try a.bindRawLabel(odd_done);
    // if (y < 0): odd ? copysign(inf, x) : +inf
    // else: odd ? x : +0.0
    try a.xorpdRegReg(cache.xmm2, cache.xmm2);
    try a.ucomisdRegReg(cache.xmm1, cache.xmm2);
    const x0_ypos = try a.label();
    try a.jcc(.ae, x0_ypos);
    try a.testRegReg(.rax, .rax);
    try a.jcc(.e, ret_inf);
    try a.movqRegXmm(.rcx, cache.xmm0);
    try a.movRegImm64(.rdx, @bitCast(@as(u64, 0x8000000000000000)));
    try a.andRegReg(.rcx, .rdx);
    try a.movRegImm64(.rdx, k_inf_bits);
    try a.orRegReg(.rcx, .rdx);
    try a.movqXmmReg(cache.xmm0, .rcx);
    try a.jmp(done);

    try a.bindRawLabel(x0_ypos);
    try a.testRegReg(.rax, .rax);
    try a.jcc(.ne, ret_x);
    try a.jmp(ret_zero);

    // Special: isInf(y)
    try a.bindRawLabel(y_is_inf);
    try a.ucomisdRegRip(cache.xmm0, k_neg_one);
    try a.jcc(.e, ret_one);
    // (|x| < 1) == (y > 0) ? 0.0 : +inf
    try a.movqRegXmm(.rax, cache.xmm0);
    try a.andRegReg(.rax, .rsi); // |x| bits
    try a.movRegImm64(.rdx, @bitCast(@as(f64, 1.0)));
    try a.xorRegReg(.r8, .r8);
    try a.cmpRegReg(.rax, .rdx);
    try a.setcc(.b, .r8); // 1 if |x| < 1
    try a.movRegReg(.r9, .rcx);
    try a.shrRegImm8(.r9, 63);
    try a.xorRegImm32(.r9, 1); // 1 if y > 0
    try a.cmpRegReg(.r8, .r9);
    try a.jcc(.e, ret_zero);
    try a.jmp(ret_inf);

    // Special: isInf(x)
    try a.bindRawLabel(x_is_inf);
    try a.testRegReg(.rax, .rax);
    const x_pinf = try a.label();
    try a.jcc(.ns, x_pinf);
    // x == -inf: pow(-0.0, -y) -> set x = -0.0, y = -y, jump to x_is_zero!
    try a.movRegImm64(.rax, @bitCast(@as(u64, 0x8000000000000000)));
    try a.movqXmmReg(cache.xmm0, .rax);
    try a.xorRegReg(.rcx, .rax); // negate y
    try a.movqXmmReg(cache.xmm1, .rcx);
    try a.jmp(x_is_zero);

    try a.bindRawLabel(x_pinf);
    try a.xorpdRegReg(cache.xmm2, cache.xmm2);
    try a.ucomisdRegReg(cache.xmm1, cache.xmm2);
    try a.jcc(.b, ret_zero);
    try a.jmp(ret_inf);

    try a.bindRawLabel(ret_one);
    try a.movsdRegRip(cache.xmm0, k_one);
    try a.jmp(done);
    try a.bindRawLabel(ret_nan);
    try a.movsdRegRip(cache.xmm0, k_qnan);
    try a.jmp(done);
    try a.bindRawLabel(ret_zero);
    try a.xorpdRegReg(cache.xmm0, cache.xmm0);
    try a.jmp(done);
    try a.bindRawLabel(ret_inf);
    try a.movsdRegRip(cache.xmm0, k_inf);
    try a.jmp(done);
    try a.bindRawLabel(ret_x);
    try a.bindRawLabel(done);
    try a.bindRawLabel(rtl.pow_f64_end);
    try a.ret();
}

fn emitMathHelpers(a: *CheckedAsm, rtl: *const RtLabels, log_tab_lbl: Label) !void {
    const need_poly_arith = a.isLabelReferenced(rtl.poly_arith);
    const need_poly_cmp = a.isLabelReferenced(rtl.poly_cmp);
    const need_pow = a.isLabelReferenced(rtl.pow_f64) or need_poly_arith;
    const need_fmod = a.isLabelReferenced(rtl.fmod_f64) or a.isLabelReferenced(rtl.c_fmod_f64) or a.isLabelReferenced(rtl.arith_mod_leaf) or need_poly_arith;
    const need_floordiv = a.isLabelReferenced(rtl.floordiv_f64) or need_poly_arith;
    const need_fdiv_cached = a.isLabelReferenced(rtl.fdiv_cached_rt);
    const need_recip_store = a.isLabelReferenced(rtl.recip_store_rt);
    const need_vec_fdiv_mod = a.isLabelReferenced(rtl.vec_fdiv_mod_rt);
    const need_recip_init = a.isLabelReferenced(rtl.recip_init_rt) or need_fdiv_cached or need_recip_store;

    // Trialed G2 (`cross-call-loop-v1`): `recip_init_rt(rdi = d)` where |d| >= 2.
    // Returns `rax = magic`, `rcx = shift`, `rdx = kind (0=pos_pow2, 1=neg_pow2, 2=pos_gen, 3=neg_gen)`.
    if (need_recip_init) {
        const ri_pos = try a.label();
        const ri_pow2 = try a.label();
        try a.bindRawLabel(rtl.recip_init_rt);
        try a.movRegReg(.r8, .rdi);
        try a.xorRegReg(.r9, .r9);
        try a.cmpRegImm32(.r8, 0);
        try a.jcc(.g, ri_pos);
        try a.negReg(.r8);
        try a.movRegImm32(.r9, 1);
        try a.bindRawLabel(ri_pos);
        try a.movRegReg(.rax, .r8);
        try a.subRegImm32(.rax, 1);
        try a.movRegReg(.rdx, .rax);
        try a.andRegReg(.rdx, .r8);
        try a.jcc(.e, ri_pow2);
        try a.bsrRegReg(.rcx, .rax); // shift = bsr(abs_d - 1) in [1..62]
        try a.movRegImm32(.rdx, 1);
        try a.shlRegCl(.rdx);
        try a.xorRegReg(.rax, .rax);
        try a.divReg(.r8);
        try a.addRegImm32(.rax, 1);
        try a.movRegReg(.rdx, .r9);
        try a.addRegImm32(.rdx, 2);
        try a.ret();
        try a.bindRawLabel(ri_pow2);
        try a.bsrRegReg(.rcx, .r8);
        try a.xorRegReg(.rax, .rax);
        try a.movRegReg(.rdx, .r9);
        try a.ret();
    }

    // Trialed G2 (`cross-call-loop-v1`): 1-entry cached signed 64-bit floor-div/mod (`rdi = x`, `rsi = d != 0`).
    // Returns `rax = floor(x / d)`, `rdx = x % d`. Preserves `rdi, rsi, rbx, rbp, r12..r15`, all XMM.
    if (need_fdiv_cached) {
        const fc_miss = try a.label();
        const fc_hit = try a.label();
        const fc_neg_gen = try a.label();
        const fc_neg_pow2 = try a.label();
        const fc_pos_pow2 = try a.label();
        const fc_d1 = try a.label();
        const fc_dm1 = try a.label();
        try a.bindRawLabel(rtl.fdiv_cached_rt);
        try a.cmpRegMem(.rsi, .r12, Ctx.RECIP_D);
        try a.jcc(.ne, fc_miss);

        try a.bindRawLabel(fc_hit);
        try a.movRegMem(.r8, .r12, Ctx.RECIP_KIND);
        try a.movRegMem(.rcx, .r12, Ctx.RECIP_SHIFT);
        try a.cmpRegImm32(.r8, 2);
        try a.jcc(.a, fc_neg_gen);
        try a.jcc(.b, fc_pos_pow2);

        // kind == 2: d > 0 non-pow2 (hottest path, straight-line fallthrough)
        try a.movRegReg(.r9, .rdi);
        try a.sarRegImm8(.r9, 63);
        try a.movRegReg(.rax, .rdi);
        try a.xorRegReg(.rax, .r9);
        try a.movRegMem(.r10, .r12, Ctx.RECIP_MAGIC);
        try a.mulReg(.r10);
        try a.movRegReg(.rax, .rdx);
        try a.shrRegCl(.rax);
        try a.xorRegReg(.rax, .r9);
        try a.movRegReg(.r10, .rax);
        try a.imulRegReg(.r10, .rsi);
        try a.movRegReg(.rdx, .rdi);
        try a.subRegReg(.rdx, .r10);
        try a.ret();

        // kind == 3: d < 0 non-pow2
        try a.bindRawLabel(fc_neg_gen);
        try a.xorRegReg(.r9, .r9);
        try a.movRegImm64(.rdx, -1);
        try a.cmpRegImm32(.rdi, 0);
        try a.cmovccRegReg(.g, .r9, .rdx);
        try a.movRegReg(.rax, .rdi);
        try a.negReg(.rax);
        try a.xorRegReg(.rax, .r9);
        try a.movRegMem(.r10, .r12, Ctx.RECIP_MAGIC);
        try a.mulReg(.r10);
        try a.movRegReg(.rax, .rdx);
        try a.shrRegCl(.rax);
        try a.xorRegReg(.rax, .r9);
        try a.movRegReg(.r10, .rax);
        try a.imulRegReg(.r10, .rsi);
        try a.movRegReg(.rdx, .rdi);
        try a.subRegReg(.rdx, .r10);
        try a.ret();

        // kind == 0 or 1: |d| = 2^k
        try a.bindRawLabel(fc_pos_pow2);
        try a.cmpRegImm32(.r8, 1);
        try a.jcc(.e, fc_neg_pow2);
        try a.movRegReg(.rax, .rdi);
        try a.sarRegCl(.rax);
        try a.movRegReg(.r10, .rax);
        try a.shlRegCl(.r10);
        try a.movRegReg(.rdx, .rdi);
        try a.subRegReg(.rdx, .r10);
        try a.ret();

        try a.bindRawLabel(fc_neg_pow2);
        try a.xorRegReg(.r9, .r9);
        try a.movRegImm64(.rdx, -1);
        try a.cmpRegImm32(.rdi, 0);
        try a.cmovccRegReg(.g, .r9, .rdx);
        try a.movRegReg(.rax, .rdi);
        try a.negReg(.rax);
        try a.xorRegReg(.rax, .r9);
        try a.shrRegCl(.rax);
        try a.xorRegReg(.rax, .r9);
        try a.movRegReg(.r10, .rax);
        try a.shlRegCl(.r10);
        try a.movRegReg(.rdx, .rdi);
        try a.addRegReg(.rdx, .r10);
        try a.ret();

        try a.bindRawLabel(fc_miss);
        try a.cmpRegImm32(.rsi, 1);
        try a.jcc(.e, fc_d1);
        try a.cmpRegImm32(.rsi, -1);
        try a.jcc(.e, fc_dm1);
        try a.push(.rdi);
        try a.movRegReg(.rdi, .rsi);
        try a.callLabel(rtl.recip_init_rt);
        try a.pop(.rdi);
        try a.movMemReg(.r12, Ctx.RECIP_D, .rsi);
        try a.movMemReg(.r12, Ctx.RECIP_MAGIC, .rax);
        try a.movMemReg(.r12, Ctx.RECIP_SHIFT, .rcx);
        try a.movMemReg(.r12, Ctx.RECIP_KIND, .rdx);
        try a.jmp(fc_hit);

        try a.bindRawLabel(fc_d1);
        try a.movRegReg(.rax, .rdi);
        try a.xorRegReg(.rdx, .rdx);
        try a.ret();

        try a.bindRawLabel(fc_dm1);
        try a.movRegReg(.rax, .rdi);
        try a.negReg(.rax);
        try a.xorRegReg(.rdx, .rdx);
        try a.ret();
    }

    // Trialed G2a (`cross-call-loop-v1`): `recip_store_rt(rdi = d != 0, rsi = *32B slot)`
    if (need_recip_store) {
        try a.bindRawLabel(rtl.recip_store_rt);
        try a.callLabel(rtl.recip_init_rt);
        try a.movMemReg(.rsi, 0, .rdi);
        try a.movMemReg(.rsi, 8, .rax);
        try a.movMemReg(.rsi, 16, .rcx);
        try a.movMemReg(.rsi, 24, .rdx);
        try a.ret();
    }

    // Trialed G2a (`cross-call-loop-v1`): 4-wide AVX2 signed 64-bit floor-div/mod runtime helper.
    // Inputs: ymm0 = 4x i64 x, rdi = *32B recip slot (+0=d,+8=magic,+16=shift,+24=kind).
    // Outputs: ymm0 = floor(x/d), ymm1 = x%d. Preserves ymm8..11, rbx, rbp, r10..r15.
    if (need_vec_fdiv_mod) {
        const is_gen = try a.label();
        const pow2_neg = try a.label();
        const gen_neg = try a.label();
        const do_mod = try a.label();

        try a.bindRawLabel(rtl.vec_fdiv_mod_rt);
        try a.movRegMem(.rax, .rdi, 24);
        try a.cmpRegImm32(.rax, 2);
        try a.jcc(.ae, is_gen);

        try avx2.vpxor256(a, cache.xmm4, cache.xmm4, cache.xmm4);
        try a.movRegMem(.rcx, .rdi, 16);
        try avx2.vpbroadcastqGpr(a, cache.xmm5, .rcx);
        try a.cmpRegImm32(.rax, 1);
        try a.jcc(.e, pow2_neg);

        try avx2.emitFloorDivPow2PosAvx2(a, cache.xmm15, cache.xmm0, cache.xmm4, cache.xmm5, cache.xmm6);
        try avx2.vpsllvq(a, cache.xmm2, cache.xmm15, cache.xmm5);
        try avx2.vpsubq(a, cache.xmm1, cache.xmm0, cache.xmm2);
        try avx2.vmovdqa(a, cache.xmm0, cache.xmm15);
        try a.ret();

        try a.bindRawLabel(pow2_neg);
        try avx2.emitFloorDivPow2NegAvx2(a, cache.xmm15, cache.xmm0, cache.xmm4, cache.xmm5, cache.xmm6);
        try avx2.vpsllvq(a, cache.xmm2, cache.xmm15, cache.xmm5);
        try avx2.vpaddq(a, cache.xmm1, cache.xmm0, cache.xmm2);
        try avx2.vmovdqa(a, cache.xmm0, cache.xmm15);
        try a.ret();

        try a.bindRawLabel(is_gen);
        try a.movRegMem(.rcx, .rdi, 8);
        try a.movRegImm64(.rdx, 0xffff_ffff);
        try avx2.vpbroadcastqGpr(a, cache.xmm3, .rdx);
        try a.movRegReg(.rsi, .rcx);
        try a.andRegReg(.rsi, .rdx);
        try avx2.vpbroadcastqGpr(a, cache.xmm1, .rsi);
        try a.shrRegImm8(.rcx, 32);
        try avx2.vpbroadcastqGpr(a, cache.xmm2, .rcx);
        try avx2.vpxor256(a, cache.xmm4, cache.xmm4, cache.xmm4);
        try a.movRegMem(.rcx, .rdi, 16);
        try avx2.vpbroadcastqGpr(a, cache.xmm5, .rcx);

        try a.cmpRegImm32(.rax, 3);
        try a.jcc(.e, gen_neg);

        try avx2.emitFloorDivPosAvx2(a, cache.xmm15, cache.xmm0, cache.xmm4, cache.xmm1, cache.xmm2, cache.xmm3, cache.xmm5, cache.xmm14, cache.xmm6, cache.xmm7, cache.xmm12, cache.xmm13);
        try a.jmp(do_mod);

        try a.bindRawLabel(gen_neg);
        try avx2.emitFloorDivNegAvx2(a, cache.xmm15, cache.xmm0, cache.xmm4, cache.xmm1, cache.xmm2, cache.xmm3, cache.xmm5, cache.xmm14, cache.xmm6, cache.xmm7, cache.xmm12, cache.xmm13);

        try a.bindRawLabel(do_mod);
        try a.movRegMem(.rcx, .rdi, 0);
        try avx2.vpbroadcastqGpr(a, cache.xmm2, .rcx);
        try avx2.emitMul64Wrap(a, cache.xmm3, cache.xmm15, cache.xmm2, cache.xmm6, cache.xmm7);
        try avx2.vpsubq(a, cache.xmm1, cache.xmm0, cache.xmm3);
        try avx2.vmovdqa(a, cache.xmm0, cache.xmm15);
        try a.ret();
    }

    if (a.isLabelReferenced(rtl.ro_iota0123)) {
        try a.emitAlign(32);
        try a.bindRawLabel(rtl.ro_iota0123);
        const iota = [_]i64{ 0, 1, 2, 3 };
        try a.emitDataBytes(std.mem.asBytes(&iota));
    }
    if (a.isLabelReferenced(rtl.ro_f64_signbit)) {
        try a.emitAlign(32);
        try a.bindRawLabel(rtl.ro_f64_signbit);
        const sign = [_]u64{ 0x8000_0000_0000_0000, 0x8000_0000_0000_0000, 0x8000_0000_0000_0000, 0x8000_0000_0000_0000 };
        try a.emitDataBytes(std.mem.asBytes(&sign));
    }
    const need_exp_log = need_pow;

    if (need_fmod) {
        try a.alignLeaf64();
        try a.bindRawLabel(rtl.arith_mod_leaf);
        try a.emitArithMod();

        // `fmod_f64(xmm0 = x, xmm1 = y) -> xmm0 = Lua floor remainder`
        try a.bindRawLabel(rtl.fmod_f64);
        try a.callLabel(rtl.arith_mod_leaf);
        try a.movqXmmReg(cache.xmm0, .rax);
        try a.ret();

        // `c_fmod_f64(xmm0 = x, xmm1 = y) -> xmm0 = exact IEEE-754 C fmod(x, y)`
        // Wraps trial-proven `arith_mod_leaf(|x|, |y|) + sign(x)`, preserving `rbx/r13..r15` and `xmm8..xmm11`.
        // NaN precedence matches pinned tier-0 (`@rem`): NaN `x` -> `x`, else NaN `y` -> `y`
        // (preserving `+nan` / `-nan` sign), else `|x| == inf` or `y == 0` -> canonical `-nan`.
        if (a.isLabelReferenced(rtl.c_fmod_f64)) {
            const cfm_nan = try a.label();
            const cfm_ret_x = try a.label();
            const cfm_ret_y = try a.label();
            try a.bindRawLabel(rtl.c_fmod_f64);
            try a.movqRegXmm(.r8, cache.xmm0);
            try a.movqRegXmm(.r9, cache.xmm1);
            try a.movRegImm64(.r10, 0x7fffffffffffffff);
            try a.movRegImm64(.r11, 0x7ff0000000000000);
            try a.movRegReg(.rax, .r8);
            try a.andRegReg(.rax, .r10);
            try a.movRegReg(.rcx, .r9);
            try a.andRegReg(.rcx, .r10);
            try a.cmpRegReg(.rax, .r11);
            try a.jcc(.a, cfm_ret_x); // x is NaN -> preserve x (including +nan/-nan sign)
            try a.cmpRegReg(.rcx, .r11);
            try a.jcc(.a, cfm_ret_y); // y is NaN -> preserve y (even when x is +-inf)
            try a.cmpRegReg(.rax, .r11);
            try a.jcc(.e, cfm_nan); // |x| == inf -> canonical -nan
            try a.cmpRegReg(.rcx, .r11);
            try a.jcc(.e, cfm_ret_x); // |y| == inf (x finite) -> x (preserving -0.0)
            try a.testRegReg(.rcx, .rcx);
            try a.jcc(.e, cfm_nan); // y == +-0 -> canonical -nan
            try a.movRegImm64(.r10, @bitCast(@as(u64, 0x8000000000000000)));
            try a.andRegReg(.r8, .r10);
            try a.push(.r8);
            try a.movqXmmReg(cache.xmm0, .rax);
            try a.movqXmmReg(cache.xmm1, .rcx);
            try a.callLabel(rtl.arith_mod_leaf);
            try a.pop(.r8);
            try a.orRegReg(.rax, .r8);
            try a.movqXmmReg(cache.xmm0, .rax);
            try a.ret();
            try a.bindRawLabel(cfm_ret_y);
            try a.movqXmmReg(cache.xmm0, .r9);
            try a.ret();
            try a.bindRawLabel(cfm_ret_x);
            try a.ret();
            try a.bindRawLabel(cfm_nan);
            try a.movRegImm64(.rax, @bitCast(@as(u64, 0xfff8000000000000)));
            try a.movqXmmReg(cache.xmm0, .rax);
            try a.ret();
        }
    }

    // `floordiv_f64(xmm0 = x, xmm1 = y) -> xmm0 = floor(x / y)`
    if (need_floordiv) {
        try a.bindRawLabel(rtl.floordiv_f64);
        try a.divsdRegReg(cache.xmm0, cache.xmm1);
        try a.roundsdRegReg(cache.xmm0, cache.xmm0, 9); // floor
        try a.ret();
    }

    const ldexp_lbl = try a.label();
    const log_lbl = try a.label();
    const exp_lbl = try a.label();
    if (need_exp_log) {
        try emitLdexpF64(a, ldexp_lbl);
        try emitLogF64(a, log_lbl, log_tab_lbl);
        try emitExpF64(a, exp_lbl, ldexp_lbl);
    }
    if (need_pow) {
        try emitPowF64(a, rtl, log_lbl, exp_lbl, ldexp_lbl);
    }

    // `poly_cmp(rdi = rel (0=eq, 1=lt, 2=le), rsi/rdx = lhs, rcx/r8 = rhs) -> rax = 0/1, r9 = 0 ok / 1 bad_cmp`
    if (need_poly_cmp) {
        try a.bindRawLabel(rtl.poly_cmp);
        try a.xorRegReg(.r9, .r9);
        const pc_order = try a.label();
        try a.testRegReg(.rdi, .rdi);
        try a.jcc(.ne, pc_order);

        // Equality (`rel == 0`): Lua 5.4 / Mahina `==`
        // Same tag: int/bool/table/closure/builtin -> payload ==; float -> ucomisd e && np; string -> str_eq!
        // Cross int/float -> exact Lua 5.4 comparison (never lossy cvtsi2sd for 2^53+1 == 2^53.0!)
        const eq_same = try a.label();
        const eq_int_flt = try a.label();
        const eq_flt_int = try a.label();
        const eq_ret0 = try a.label();
        const eq_ret1 = try a.label();

        try a.cmpRegReg(.rdx, .r8);
        try a.jcc(.e, eq_same);
        try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, eq_flt_int);
        try a.cmpRegImm32(.r8, @backingInt(cfg.ValTag.float));
        try a.jcc(.e, eq_int_flt);
        try a.jmp(eq_ret0);

        try a.bindRawLabel(eq_flt_int);
        try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.float));
        try a.jcc(.ne, eq_ret0);
        try a.cmpRegImm32(.r8, @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, eq_ret0);
        // Swap so rsi=int, rcx=float
        try a.movRegReg(.rax, .rsi);
        try a.movRegReg(.rsi, .rcx);
        try a.movRegReg(.rcx, .rax);

        // Exact int (rsi) == float (rcx):
        // True iff float is in [-2^63, 2^63), integral (`trunc(f) == f`), and `cvttsd2si(f) == rsi`!
        try a.bindRawLabel(eq_int_flt);
        const k_min63 = try a.constF64(@bitCast(@as(f64, -0x1p63)));
        const k_max63 = try a.constF64(@bitCast(@as(f64, 0x1p63)));
        try a.movqXmmReg(cache.xmm0, .rcx);
        try a.ucomisdRegRip(cache.xmm0, k_min63);
        try a.jcc(.b, eq_ret0);
        try a.jcc(.p, eq_ret0);
        try a.ucomisdRegRip(cache.xmm0, k_max63);
        try a.jcc(.ae, eq_ret0);
        try a.roundsdRegReg(cache.xmm1, cache.xmm0, 11); // trunc
        try a.ucomisdRegReg(cache.xmm0, cache.xmm1);
        try a.jcc(.ne, eq_ret0);
        try a.cvttsd2siRegReg(.rax, cache.xmm0);
        try a.cmpRegReg(.rax, .rsi);
        try a.jcc(.e, eq_ret1);
        try a.jmp(eq_ret0);

        try a.bindRawLabel(eq_same);
        const eqs_flt = try a.label();
        const eqs_str = try a.label();
        try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.nil));
        try a.jcc(.e, eq_ret1);
        try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.float));
        try a.jcc(.e, eqs_flt);
        try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.string));
        try a.jcc(.e, eqs_str);
        try a.cmpRegReg(.rsi, .rcx);
        try a.jcc(.e, eq_ret1);
        try a.jmp(eq_ret0);

        try a.bindRawLabel(eqs_flt);
        try a.movqXmmReg(cache.xmm0, .rsi);
        try a.movqXmmReg(cache.xmm1, .rcx);
        try a.ucomisdRegReg(cache.xmm0, cache.xmm1);
        try a.jcc(.p, eq_ret0);
        try a.jcc(.e, eq_ret1);
        try a.jmp(eq_ret0);

        try a.bindRawLabel(eqs_str);
        try a.movRegReg(.rdi, .rsi);
        try a.movRegReg(.rsi, .rcx);
        try a.callLabel(rtl.str_eq);
        try a.xorRegReg(.r9, .r9);
        try a.ret();

        try a.bindRawLabel(eq_ret1);
        try a.movRegImm32(.rax, 1);
        try a.ret();
        try a.bindRawLabel(eq_ret0);
        try a.xorRegReg(.rax, .rax);
        try a.ret();

        // Ordered comparison (`rel == 1 (<)` or `rel == 2 (<=)`)
        try a.bindRawLabel(pc_order);
        const ord_str = try a.label();
        const ord_ii = try a.label();
        const ord_ff = try a.label();
        const ord_if = try a.label();
        const ord_fi = try a.label();
        const ord_bad = try a.label();

        try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.int));
        try a.jcc(.e, ord_ii);
        try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.float));
        try a.jcc(.e, ord_ff);
        try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.string));
        try a.jcc(.ne, ord_bad);
        try a.cmpRegImm32(.r8, @backingInt(cfg.ValTag.string));
        try a.jcc(.ne, ord_bad);
        try a.bindRawLabel(ord_str);
        try a.push(.rdi);
        try a.movRegReg(.rdi, .rsi);
        try a.movRegReg(.rsi, .rcx);
        try a.callLabel(rtl.str_cmp);
        try a.pop(.rdi);
        try a.xorRegReg(.r9, .r9);
        const os_le = try a.label();
        try a.cmpRegImm32(.rdi, 2);
        try a.jcc(.e, os_le);
        try a.cmpRegImm32(.rax, 0);
        try a.setcc(.l, .rax);
        try a.movzxRegReg8(.rax, .rax);
        try a.ret();
        try a.bindRawLabel(os_le);
        try a.cmpRegImm32(.rax, 0);
        try a.setcc(.le, .rax);
        try a.movzxRegReg8(.rax, .rax);
        try a.ret();

        try a.bindRawLabel(ord_ii);
        try a.cmpRegImm32(.r8, @backingInt(cfg.ValTag.float));
        try a.jcc(.e, ord_if);
        try a.cmpRegImm32(.r8, @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, ord_bad);
        const oii_le = try a.label();
        try a.cmpRegImm32(.rdi, 2);
        try a.jcc(.e, oii_le);
        try a.cmpRegReg(.rsi, .rcx);
        try a.setcc(.l, .rax);
        try a.movzxRegReg8(.rax, .rax);
        try a.ret();
        try a.bindRawLabel(oii_le);
        try a.cmpRegReg(.rsi, .rcx);
        try a.setcc(.le, .rax);
        try a.movzxRegReg8(.rax, .rax);
        try a.ret();

        try a.bindRawLabel(ord_ff);
        try a.cmpRegImm32(.r8, @backingInt(cfg.ValTag.int));
        try a.jcc(.e, ord_fi);
        try a.cmpRegImm32(.r8, @backingInt(cfg.ValTag.float));
        try a.jcc(.ne, ord_bad);
        try a.movqXmmReg(cache.xmm0, .rsi);
        try a.movqXmmReg(cache.xmm1, .rcx);
        const do_ucomi = try a.label();
        try a.bindRawLabel(do_ucomi);
        const off_le = try a.label();
        try a.cmpRegImm32(.rdi, 2);
        try a.jcc(.e, off_le);
        try a.ucomisdRegReg(cache.xmm0, cache.xmm1);
        try a.jcc(.p, eq_ret0); // NaN -> false
        try a.jcc(.b, eq_ret1);
        try a.jmp(eq_ret0);
        try a.bindRawLabel(off_le);
        try a.ucomisdRegReg(cache.xmm0, cache.xmm1);
        try a.jcc(.p, eq_ret0); // NaN -> false
        try a.jcc(.be, eq_ret1);
        try a.jmp(eq_ret0);

        // Exact int (rsi) vs float (rcx) ordered comparison (Lua 5.4 exact rules!)
        try a.bindRawLabel(ord_if);
        try a.movqXmmReg(cache.xmm1, .rcx);
        try a.ucomisdRegReg(cache.xmm1, cache.xmm1);
        try a.jcc(.p, eq_ret0); // NaN -> false
        try a.ucomisdRegRip(cache.xmm1, k_max63);
        try a.jcc(.ae, eq_ret1); // f >= 2^63 -> i < f is always true!
        try a.ucomisdRegRip(cache.xmm1, k_min63);
        try a.jcc(.b, eq_ret0); // f < -2^63 -> i < f is always false!
        // Compare i against floor(f) for `<=`, or ceil(f) for `<`!
        const oif_le = try a.label();
        try a.cmpRegImm32(.rdi, 2);
        try a.jcc(.e, oif_le);
        // i < f  <=>  i < ceil(f)  (with ceil(f) == 2^63 handled: if ceil(f) >= 2^63 -> true!)
        try a.roundsdRegReg(cache.xmm0, cache.xmm1, 10); // ceil(f)
        try a.ucomisdRegRip(cache.xmm0, k_max63);
        try a.jcc(.ae, eq_ret1);
        try a.cvttsd2siRegReg(.rax, cache.xmm0);
        try a.cmpRegReg(.rsi, .rax);
        try a.jcc(.l, eq_ret1);
        try a.jmp(eq_ret0);
        try a.bindRawLabel(oif_le);
        // i <= f <=> i <= floor(f)
        try a.roundsdRegReg(cache.xmm0, cache.xmm1, 9); // floor(f)
        try a.cvttsd2siRegReg(.rax, cache.xmm0);
        try a.cmpRegReg(.rsi, .rax);
        try a.jcc(.le, eq_ret1);
        try a.jmp(eq_ret0);

        // Exact float (rsi) vs int (rcx) ordered comparison
        try a.bindRawLabel(ord_fi);
        try a.movqXmmReg(cache.xmm0, .rsi);
        try a.ucomisdRegReg(cache.xmm0, cache.xmm0);
        try a.jcc(.p, eq_ret0); // NaN -> false
        try a.ucomisdRegRip(cache.xmm0, k_max63);
        try a.jcc(.ae, eq_ret0); // f >= 2^63 -> f < i is false!
        try a.ucomisdRegRip(cache.xmm0, k_min63);
        try a.jcc(.b, eq_ret1); // f < -2^63 -> f < i is true!
        const ofi_le = try a.label();
        try a.cmpRegImm32(.rdi, 2);
        try a.jcc(.e, ofi_le);
        // f < i <=> floor(f) < i
        try a.roundsdRegReg(cache.xmm1, cache.xmm0, 9); // floor(f)
        try a.cvttsd2siRegReg(.rax, cache.xmm1);
        try a.cmpRegReg(.rax, .rcx);
        try a.jcc(.l, eq_ret1);
        try a.jmp(eq_ret0);
        try a.bindRawLabel(ofi_le);
        // f <= i <=> ceil(f) <= i (if ceil(f) >= 2^63 -> false!)
        try a.roundsdRegReg(cache.xmm1, cache.xmm0, 10); // ceil(f)
        try a.ucomisdRegRip(cache.xmm1, k_max63);
        try a.jcc(.ae, eq_ret0);
        try a.cvttsd2siRegReg(.rax, cache.xmm1);
        try a.cmpRegReg(.rax, .rcx);
        try a.jcc(.le, eq_ret1);
        try a.jmp(eq_ret0);

        try a.bindRawLabel(ord_bad);
        try a.movRegImm32(.r9, 1);
        try a.ret();
    }

    // `poly_arith(rdi = op 0:add 1:sub 2:mul 3:div 4:idiv 5:mod 6:pow, rsi/rdx = lhs, rcx/r8 = rhs)`
    // -> `rax/rdx = res, r9 = 0 ok / 1 bad_lhs / 2 bad_rhs / 3 int_div0`
    if (need_poly_arith) {
        try a.bindRawLabel(rtl.poly_arith);
        try a.xorRegReg(.r9, .r9);
        const pa_bad_l = try a.label();
        const pa_bad_r = try a.label();
        const pa_div0 = try a.label();
        const pa_both_int = try a.label();
        const pa_flt = try a.label();

        // Verify lhs is int or float
        const pl_ok = try a.label();
        try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.int));
        try a.jcc(.e, pl_ok);
        try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.float));
        try a.jcc(.e, pl_ok);
        try a.jmp(pa_bad_l);
        try a.bindRawLabel(pl_ok);
        // Verify rhs is int or float
        const pr_ok = try a.label();
        try a.cmpRegImm32(.r8, @backingInt(cfg.ValTag.int));
        try a.jcc(.e, pr_ok);
        try a.cmpRegImm32(.r8, @backingInt(cfg.ValTag.float));
        try a.jcc(.e, pr_ok);
        try a.jmp(pa_bad_r);
        try a.bindRawLabel(pr_ok);

        // If op is div (3) or pow (6), always float!
        try a.cmpRegImm32(.rdi, 3);
        try a.jcc(.e, pa_flt);
        try a.cmpRegImm32(.rdi, 6);
        try a.jcc(.e, pa_flt);
        // If both int -> pa_both_int
        try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, pa_flt);
        try a.cmpRegImm32(.r8, @backingInt(cfg.ValTag.int));
        try a.jcc(.e, pa_both_int);

        // Float path: convert lhs -> xmm0, rhs -> xmm1
        try a.bindRawLabel(pa_flt);
        const l_is_f = try a.label();
        const l_conv_done = try a.label();
        try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.float));
        try a.jcc(.e, l_is_f);
        try a.cvtsi2sdRegReg(cache.xmm0, .rsi);
        try a.jmp(l_conv_done);
        try a.bindRawLabel(l_is_f);
        try a.movqXmmReg(cache.xmm0, .rsi);
        try a.bindRawLabel(l_conv_done);

        const r_is_f = try a.label();
        const r_conv_done = try a.label();
        try a.cmpRegImm32(.r8, @backingInt(cfg.ValTag.float));
        try a.jcc(.e, r_is_f);
        try a.cvtsi2sdRegReg(cache.xmm1, .rcx);
        try a.jmp(r_conv_done);
        try a.bindRawLabel(r_is_f);
        try a.movqXmmReg(cache.xmm1, .rcx);
        try a.bindRawLabel(r_conv_done);

        const pf_sub = try a.label();
        const pf_mul = try a.label();
        const pf_div = try a.label();
        const pf_idiv = try a.label();
        const pf_mod = try a.label();
        const pf_pow = try a.label();
        const pf_done = try a.label();

        try a.cmpRegImm32(.rdi, 1);
        try a.jcc(.e, pf_sub);
        try a.cmpRegImm32(.rdi, 2);
        try a.jcc(.e, pf_mul);
        try a.cmpRegImm32(.rdi, 3);
        try a.jcc(.e, pf_div);
        try a.cmpRegImm32(.rdi, 4);
        try a.jcc(.e, pf_idiv);
        try a.cmpRegImm32(.rdi, 5);
        try a.jcc(.e, pf_mod);
        try a.cmpRegImm32(.rdi, 6);
        try a.jcc(.e, pf_pow);
        try a.addsdRegReg(cache.xmm0, cache.xmm1);
        try a.jmp(pf_done);
        try a.bindRawLabel(pf_sub);
        try a.subsdRegReg(cache.xmm0, cache.xmm1);
        try a.jmp(pf_done);
        try a.bindRawLabel(pf_mul);
        try a.mulsdRegReg(cache.xmm0, cache.xmm1);
        try a.jmp(pf_done);
        try a.bindRawLabel(pf_div);
        try a.divsdRegReg(cache.xmm0, cache.xmm1);
        try a.jmp(pf_done);
        try a.bindRawLabel(pf_idiv);
        try a.callLabel(rtl.floordiv_f64);
        try a.jmp(pf_done);
        try a.bindRawLabel(pf_mod);
        try a.callLabel(rtl.fmod_f64);
        try a.jmp(pf_done);
        try a.bindRawLabel(pf_pow);
        try a.callLabel(rtl.pow_f64);
        try a.bindRawLabel(pf_done);
        try a.movqRegXmm(.rax, cache.xmm0);
        try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.float));
        try a.xorRegReg(.r9, .r9);
        try a.ret();

        // Int-int path (add, sub, mul, idiv, mod)
        try a.bindRawLabel(pa_both_int);
        const pi_sub = try a.label();
        const pi_mul = try a.label();
        const pi_idiv = try a.label();
        const pi_mod = try a.label();
        const pi_done = try a.label();

        try a.movRegReg(.rax, .rsi);
        try a.cmpRegImm32(.rdi, 1);
        try a.jcc(.e, pi_sub);
        try a.cmpRegImm32(.rdi, 2);
        try a.jcc(.e, pi_mul);
        try a.cmpRegImm32(.rdi, 4);
        try a.jcc(.e, pi_idiv);
        try a.cmpRegImm32(.rdi, 5);
        try a.jcc(.e, pi_mod);
        try a.addRegReg(.rax, .rcx);
        try a.jmp(pi_done);
        try a.bindRawLabel(pi_sub);
        try a.subRegReg(.rax, .rcx);
        try a.jmp(pi_done);
        try a.bindRawLabel(pi_mul);
        try a.imulRegReg(.rax, .rcx);
        try a.jmp(pi_done);

        // Exact Lua 5.4 integer floor division & modulo (handles INT64_MIN // -1 and div0!)
        try a.bindRawLabel(pi_idiv);
        try a.testRegReg(.rcx, .rcx);
        try a.jcc(.e, pa_div0);
        const idiv_normal = try a.label();
        try a.cmpRegImm32(.rcx, -1);
        try a.jcc(.ne, idiv_normal);
        try a.negReg(.rax);
        try a.jmp(pi_done);
        try a.bindRawLabel(idiv_normal);
        try a.cqo();
        try a.idivReg(.rcx); // rax = q, rdx = r
        // Floor adjust: if r != 0 && (r ^ rcx) < 0: q -= 1
        try a.testRegReg(.rdx, .rdx);
        try a.jcc(.e, pi_done);
        try a.xorRegReg(.rdx, .rcx);
        try a.jcc(.ns, pi_done);
        try a.subRegImm32(.rax, 1);
        try a.jmp(pi_done);

        try a.bindRawLabel(pi_mod);
        try a.testRegReg(.rcx, .rcx);
        try a.jcc(.e, pa_div0);
        const imod_normal = try a.label();
        try a.cmpRegImm32(.rcx, -1);
        try a.jcc(.ne, imod_normal);
        try a.xorRegReg(.rax, .rax); // x % -1 == 0 (incl INT64_MIN!)
        try a.jmp(pi_done);
        try a.bindRawLabel(imod_normal);
        try a.cqo();
        try a.idivReg(.rcx); // rdx = r
        try a.movRegReg(.rax, .rdx);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, pi_done);
        try a.movRegReg(.r10, .rax);
        try a.xorRegReg(.r10, .rcx);
        try a.jcc(.ns, pi_done);
        try a.addRegReg(.rax, .rcx);

        try a.bindRawLabel(pi_done);
        try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.int));
        try a.xorRegReg(.r9, .r9);
        try a.ret();

        try a.bindRawLabel(pa_bad_l);
        try a.movRegReg(.rax, .rdx);
        try a.movRegImm32(.r9, 1);
        try a.ret();
        try a.bindRawLabel(pa_bad_r);
        try a.movRegReg(.rax, .r8);
        try a.movRegImm32(.r9, 2);
        try a.ret();
        try a.bindRawLabel(pa_div0);
        try a.movRegImm32(.r9, 3);
        try a.ret();
    }
}

// ---------------------------------------------------------------------------
// 5. Unified Self-Describing Containers (`tbl_new`, `tbl_get`, `tbl_set`, `tbl_len`, `tbl_promote_dyn`)
// ---------------------------------------------------------------------------

/// Emit inline key normalization: float with exact i64 value -> int; NaN -> CF/ZF signal.
/// Input: `rdx = key_payload, rcx = key_tag`. Jumps to `nan_lbl` if key is NaN (or nil if `reject_nil`).
fn emitNormalizeKey(a: *CheckedAsm, k_min63: Label, k_max63: Label, nan_lbl: Label) !void {
    const done = try a.label();
    try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.float));
    try a.jcc(.ne, done);
    try a.movqXmmReg(cache.xmm0, .rdx);
    try a.ucomisdRegReg(cache.xmm0, cache.xmm0);
    try a.jcc(.p, nan_lbl); // NaN!
    // Normalize -0.0 -> int 0 and any integral float in [-2^63, 2^63) -> int
    try a.ucomisdRegRip(cache.xmm0, k_min63);
    try a.jcc(.b, done);
    try a.ucomisdRegRip(cache.xmm0, k_max63);
    try a.jcc(.ae, done);
    try a.roundsdRegReg(cache.xmm1, cache.xmm0, 11); // trunc
    try a.ucomisdRegReg(cache.xmm0, cache.xmm1);
    try a.jcc(.ne, done);
    try a.cvttsd2siRegReg(.rdx, cache.xmm0);
    try a.movRegImm32(.rcx, @backingInt(cfg.ValTag.int));
    try a.bindRawLabel(done);
}

/// Emit inline hash32 of normalized key `(rdx = payload, rcx = tag)` -> `eax = hash32` (non-zero).
fn emitHashKey(a: *CheckedAsm) !void {
    const h_str = try a.label();
    const h_done = try a.label();
    try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.string));
    try a.jcc(.e, h_str);
    // Splitmix64 -> 32-bit
    try a.movRegReg(.rax, .rdx);
    try a.movRegReg(.r10, .rax);
    try a.shrRegImm8(.r10, 32);
    try a.xorRegReg(.rax, .r10);
    try a.xorRegReg(.rax, .rcx);
    try a.movRegImm64(.r10, @bitCast(@as(u64, 0x9e3779b97f4a7c15)));
    try a.imulRegReg(.rax, .r10);
    try a.shrRegImm8(.rax, 32);
    try a.jmp(h_done);
    try a.bindRawLabel(h_str);
    try a.movRegMem32(.rax, .rdx, StrObj.HASH);
    try a.bindRawLabel(h_done);
    const h_nz = try a.label();
    try a.testRegReg(.rax, .rax);
    try a.jcc(.ne, h_nz);
    try a.movRegImm32(.rax, 1);
    try a.bindRawLabel(h_nz);
}

/// Emit `BorderInfo` histogram delta for non-negative int keys `0 <= key < 2^31`
/// (exact `src/table.zig:608` `countKey`: key=0 -> bin[0], key=1 -> bin[1], key=2..3 -> bin[2], ...).
/// `rdi = TableHdr*, rsi = key_i64, edx = delta (+1 or -1)`. Clobbers `rax, rcx`.
fn emitBorderDelta(a: *CheckedAsm) !void {
    // Always invalidate border_valid bit (bit 1 of FLAGS), even on negative integer keys
    // that can alter VM_HASH_COUNT or trigger a rehash.
    try a.movzxRegMem8(.rax, .rdi, Tbl.FLAGS);
    try a.andRegImm32(.rax, ~@as(i32, 2));
    try a.movByteMemReg(.rdi, Tbl.FLAGS, .rax);
    const bd_done = try a.label();
    try a.cmpRegImm32(.rsi, 0);
    try a.jcc(.l, bd_done);
    // Check key < 2^31 (0x80000000)
    try a.movRegImm64(.rax, 0x80000000);
    try a.cmpRegReg(.rsi, .rax);
    try a.jcc(.ae, bd_done);
    // k = (key == 0) ? 0 : bsr32(key) + 1
    try a.xorRegReg(.rcx, .rcx);
    const bd_k_ready = try a.label();
    try a.testRegReg(.rsi, .rsi);
    try a.jcc(.e, bd_k_ready);
    try a.bsrRegReg32(.rcx, .rsi);
    try a.incReg(.rcx);
    try a.bindRawLabel(bd_k_ready);
    // bin[k] += edx; small += edx
    try a.loadRegMemSib(.rax, .rdi, .rcx, 4, false, Tbl.BORDER_BINS);
    try a.addRegReg(.rax, .rdx);
    try a.storeMemSibReg(.rdi, .rcx, 4, Tbl.BORDER_BINS, .rax);
    try a.movRegMem32(.rax, .rdi, Tbl.BORDER_SMALL);
    try a.addRegReg(.rax, .rdx);
    try a.movMemReg32(.rdi, Tbl.BORDER_SMALL, .rax);
    try a.bindRawLabel(bd_done);
}

fn emitTableHelpers(
    a: *CheckedAsm,
    lay: *const layout.LayoutResult,
    rtl: *const RtLabels,
) !void {
    const need_tbl_get = a.isLabelReferenced(rtl.tbl_get);
    const need_tbl_set = a.isLabelReferenced(rtl.tbl_set);
    const need_tbl_len = a.isLabelReferenced(rtl.tbl_len);
    const need_tbl_promote = a.isLabelReferenced(rtl.tbl_promote_dyn) or need_tbl_set;
    const need_dyn_insert = need_tbl_set or need_tbl_promote;
    const need_dyn_grow = need_dyn_insert;
    const need_dyn_find = need_tbl_len or need_dyn_insert;
    const need_tbl_new = a.isLabelReferenced(rtl.tbl_new);
    const need_tbl_drop_children = a.isLabelReferenced(rtl.tbl_drop_children) or (lay.any_owns_children and (a.isLabelReferenced(rtl.tbl_drop) or need_dyn_insert or need_tbl_set));
    const need_tbl_drop = a.isLabelReferenced(rtl.tbl_drop) or need_tbl_drop_children;
    const need_bool_stride_1bit = a.isLabelReferenced(rtl.bool_stride_1bit);
    const need_bool_stride_2bit = a.isLabelReferenced(rtl.bool_stride_2bit);
    const need_bool_fill_1bit = a.isLabelReferenced(rtl.bool_fill_1bit) or need_bool_stride_1bit;
    const need_bool_fill_2bit = a.isLabelReferenced(rtl.bool_fill_2bit) or need_bool_stride_2bit;
    const need_bool_fill_1byte = a.isLabelReferenced(rtl.bool_fill_1byte);
    const need_bool_zero_avx2 = a.isLabelReferenced(rtl.bool_zero_avx2);
    const need_dense_reserve = a.isLabelReferenced(rtl.dense_reserve) or need_tbl_set or
        need_bool_fill_1bit or need_bool_fill_2bit or need_bool_fill_1byte or
        need_bool_stride_1bit or need_bool_stride_2bit;
    if (!need_tbl_get and !need_tbl_set and !need_tbl_len and !need_tbl_promote and !need_tbl_new and
        !need_tbl_drop and !need_dense_reserve and !need_bool_zero_avx2)
    {
        return;
    }

    const k_min63 = if (need_tbl_get or need_tbl_set) try a.constF64(@bitCast(@as(f64, -0x1p63))) else try a.label();
    const k_max63 = if (need_tbl_get or need_tbl_set) try a.constF64(@bitCast(@as(f64, 0x1p63))) else try a.label();
    const dyn_insert_raw = try a.label();
    const dyn_find_i64 = try a.label();
    const dyn_grow = try a.label();
    const bool_present_i64 = try a.label();
    const bool_recount_bins = try a.label();
    const bool_track_border = try a.label();

    // `tbl_new(rdi = TableKind, rsi = field_count, rdx = schema_id) -> rax = TableHdr*`
    if (need_tbl_new) {
        try a.bindRawLabel(rtl.tbl_new);
        try a.push(.rbx);
        try a.push(.r13);
        try a.push(.r14);
        try a.movRegReg(.rbx, .rdi); // kind
        try a.movRegReg(.r13, .rsi); // field_count
        try a.movRegReg(.r14, .rdx); // schema_id
        const tn_rec = try a.label();
        const tn_alloc = try a.label();
        const tn_got_ptr = try a.label();
        try a.cmpRegImm32(.rbx, @backingInt(layout.TableKind.record));
        try a.jcc(.e, tn_rec);
        // Deterministic free-list reuse for uniquely-owned overwritten non-record tables (ZERO tracing GC!)
        const tn_tbl_miss = try a.label();
        try a.movRegMem(.rax, .r12, Ctx.TBL_FREE);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, tn_tbl_miss);
        try a.movRegMem(.rcx, .rax, 0);
        try a.movMemReg(.r12, Ctx.TBL_FREE, .rcx);
        try a.push(.rax);
        try a.movRegReg(.rdi, .rax);
        try a.movRegImm32(.rcx, Tbl.HEAP_HDR_SIZE / 8);
        try a.xorRegReg(.rax, .rax);
        try a.repStosq();
        try a.pop(.rax);
        try a.jmp(tn_got_ptr);
        try a.bindRawLabel(tn_tbl_miss);
        try a.movRegImm32(.rdi, Tbl.HEAP_HDR_SIZE);
        try a.jmp(tn_alloc);
        try a.bindRawLabel(tn_rec);
        try a.movRegReg(.rdi, .r13);
        try a.shlRegImm8(.rdi, 4);
        try a.addRegImm32(.rdi, Tbl.REC_HEADER_SIZE);
        if (lay.needs_record_table) {
            // Deterministic O(1) power-of-2 bucket reuse via BUF_FREE (handles all mixed record sizes!)
            try a.callLabel(rtl.buf_alloc);
            try a.jmp(tn_got_ptr);
        }
        try a.bindRawLabel(tn_alloc);
        try a.callLabel(rtl.arena_alloc);
        try a.bindRawLabel(tn_got_ptr);
        try a.movByteMemReg(.rax, Tbl.KIND, .rbx);
        try a.movMemReg32(.rax, Tbl.SCHEMA_ID, .r14);
        // Store field_count u16 at +2
        try a.movByteMemReg(.rax, Tbl.FIELD_COUNT, .r13);
        try a.pop(.r14);
        try a.pop(.r13);
        try a.pop(.rbx);
        try a.ret();
    }

    // `tbl_drop_children(rdi = TableHdr*)`: recursively drops all uniquely-owned `.table` children
    // when `Tbl.FLAGS & FLAG_OWNS_CHILDREN != 0` (trialed in `table-fallback-v1`, ZERO tracing GC!).
    if (need_tbl_drop_children) {
        try a.bindRawLabel(rtl.tbl_drop_children);
        const tdc_ret = try a.label();
        try a.testRegReg(.rdi, .rdi);
        try a.jcc(.e, tdc_ret);
        try a.movzxRegMem8(.rax, .rdi, Tbl.FLAGS);
        try a.andRegImm32(.rax, Tbl.FLAG_OWNS_CHILDREN);
        try a.jcc(.e, tdc_ret);
        try a.push(.rbx);
        try a.push(.r13);
        try a.push(.r14);
        try a.movRegReg(.rbx, .rdi);
        const tdc_nonrec = try a.label();
        const tdc_pop = try a.label();
        try a.cmpByteMemImm(.rbx, Tbl.KIND, @backingInt(layout.TableKind.record));
        try a.jcc(.ne, tdc_nonrec);
        // Walk `.record` fields `0 .. FIELD_COUNT - 1`
        try a.movzxRegMem16(.r13, .rbx, Tbl.FIELD_COUNT);
        try a.xorRegReg(.r14, .r14);
        const tdc_rec_lp = try a.label();
        const tdc_rec_nxt = try a.label();
        try a.bindRawLabel(tdc_rec_lp);
        try a.cmpRegReg(.r14, .r13);
        try a.jcc(.ae, tdc_pop);
        try a.movRegReg(.rax, .r14);
        try a.shlRegImm8(.rax, 4);
        try a.addRegReg(.rax, .rbx);
        try a.cmpQwordMemImm8(.rax, Tbl.REC_HEADER_SIZE + 8, @backingInt(cfg.ValTag.table));
        try a.jcc(.ne, tdc_rec_nxt);
        try a.movRegMem(.rdi, .rax, Tbl.REC_HEADER_SIZE);
        try a.movMemImm32(.rax, Tbl.REC_HEADER_SIZE, 0);
        try a.movMemImm32(.rax, Tbl.REC_HEADER_SIZE + 8, 0);
        try a.testRegReg(.rdi, .rdi);
        try a.jcc(.e, tdc_rec_nxt);
        try a.callLabel(rtl.tbl_drop);
        try a.bindRawLabel(tdc_rec_nxt);
        try a.incReg(.r14);
        try a.jmp(tdc_rec_lp);

        // Walk `.dynamic` or `.boxed9` slots `0 .. CAP - 1`
        try a.bindRawLabel(tdc_nonrec);
        const tdc_try_b9 = try a.label();
        try a.cmpByteMemImm(.rbx, Tbl.KIND, @backingInt(layout.TableKind.dynamic));
        try a.jcc(.ne, tdc_try_b9);
        try a.movRegMem(.r13, .rbx, Tbl.CAP);
        try a.movRegMem(.r14, .rbx, Tbl.DATA_PTR);
        try a.testRegReg(.r14, .r14);
        try a.jcc(.e, tdc_pop);
        const tdc_dyn_lp = try a.label();
        const tdc_dyn_nxt = try a.label();
        try a.bindRawLabel(tdc_dyn_lp);
        try a.testRegReg(.r13, .r13);
        try a.jcc(.e, tdc_pop);
        try a.cmpByteMemImm(.r14, Tbl.SLOT_KTAG, 0);
        try a.jcc(.e, tdc_dyn_nxt);
        try a.cmpByteMemImm(.r14, Tbl.SLOT_VTAG, @backingInt(cfg.ValTag.table));
        try a.jcc(.ne, tdc_dyn_nxt);
        try a.movRegMem(.rdi, .r14, Tbl.SLOT_VAL);
        try a.movByteMemImm(.r14, Tbl.SLOT_VTAG, 0);
        try a.testRegReg(.rdi, .rdi);
        try a.jcc(.e, tdc_dyn_nxt);
        try a.callLabel(rtl.tbl_drop);
        try a.bindRawLabel(tdc_dyn_nxt);
        try a.addRegImm32(.r14, Tbl.SLOT_SIZE);
        try a.subRegImm32(.r13, 1);
        try a.jmp(tdc_dyn_lp);

        try a.bindRawLabel(tdc_try_b9);
        try a.cmpByteMemImm(.rbx, Tbl.KIND, @backingInt(layout.TableKind.boxed9));
        try a.jcc(.ne, tdc_pop);
        try a.movRegMem(.r13, .rbx, Tbl.CAP);
        try a.movRegMem(.r14, .rbx, Tbl.DATA_PTR);
        try a.testRegReg(.r14, .r14);
        try a.jcc(.e, tdc_pop);
        try a.movRegMem(.rax, .rbx, Tbl.AUX_PTR);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, tdc_pop);
        try a.push(.r15);
        try a.movRegReg(.r15, .rax); // tags_ptr
        const tdc_b9_lp = try a.label();
        const tdc_b9_nxt = try a.label();
        const tdc_b9_done = try a.label();
        try a.bindRawLabel(tdc_b9_lp);
        try a.testRegReg(.r13, .r13);
        try a.jcc(.e, tdc_b9_done);
        try a.cmpByteMemImm(.r15, 0, @backingInt(cfg.ValTag.table));
        try a.jcc(.ne, tdc_b9_nxt);
        try a.movRegMem(.rdi, .r14, 0);
        try a.movByteMemImm(.r15, 0, 0);
        try a.testRegReg(.rdi, .rdi);
        try a.jcc(.e, tdc_b9_nxt);
        try a.callLabel(rtl.tbl_drop);
        try a.bindRawLabel(tdc_b9_nxt);
        try a.addRegImm32(.r14, 8);
        try a.incReg(.r15);
        try a.subRegImm32(.r13, 1);
        try a.jmp(tdc_b9_lp);
        try a.bindRawLabel(tdc_b9_done);
        try a.pop(.r15);

        try a.bindRawLabel(tdc_pop);
        try a.pop(.r14);
        try a.pop(.r13);
        try a.pop(.rbx);
        try a.bindRawLabel(tdc_ret);
        try a.ret();
    }

    // `tbl_drop(rdi = TableHdr*)`: deterministic recursive drop of uniquely-owned container + backing buffer (ZERO GC!)
    if (need_tbl_drop) {
        try a.bindRawLabel(rtl.tbl_drop);
        const td_done = try a.label();
        const td_nonrec = try a.label();
        try a.testRegReg(.rdi, .rdi);
        try a.jcc(.e, td_done);
        try a.push(.rbx);
        try a.movRegReg(.rbx, .rdi);
        if (lay.any_owns_children) {
            const td_no_ch = try a.label();
            try a.movzxRegMem8(.rax, .rbx, Tbl.FLAGS);
            try a.andRegImm32(.rax, Tbl.FLAG_OWNS_CHILDREN);
            try a.jcc(.e, td_no_ch);
            try a.movRegReg(.rdi, .rbx);
            try a.callLabel(rtl.tbl_drop_children);
            try a.bindRawLabel(td_no_ch);
        }
        try a.cmpByteMemImm(.rbx, Tbl.KIND, @backingInt(layout.TableKind.record));
        try a.jcc(.ne, td_nonrec);
        // Return `.record` block to power-of-2 `Ctx.BUF_FREE[b]` bucket (same formula as `buf_alloc`)
        try a.movzxRegMem16(.rcx, .rbx, Tbl.FIELD_COUNT);
        try a.shlRegImm8(.rcx, 4);
        try a.addRegImm32(.rcx, Tbl.REC_HEADER_SIZE);
        const td_rec_done = try a.label();
        try a.cmpRegImm32(.rcx, 32768);
        try a.jcc(.a, td_rec_done);
        try a.movRegImm32(.rdx, 1); // bucket_p1 = 1 for <= 64 B
        const td_got_b = try a.label();
        try a.cmpRegImm32(.rcx, 64);
        try a.jcc(.be, td_got_b);
        try a.subRegImm32(.rcx, 1);
        try a.bsrRegReg32(.rdx, .rcx);
        try a.subRegImm32(.rdx, 4); // (bsr - 5) + 1
        try a.bindRawLabel(td_got_b);
        try a.movRegReg(.rdi, .rbx);
        try a.xorRegReg(.rsi, .rsi);
        try a.callLabel(rtl.buf_free);
        try a.bindRawLabel(td_rec_done);
        try a.pop(.rbx);
        try a.ret();

        try a.bindRawLabel(td_nonrec);
        try a.movRegMem(.rdi, .rbx, Tbl.DATA_PTR);
        try a.movRegMem(.rsi, .rbx, Tbl.DYN_NODE_PTR);
        try a.movRegMem32(.rdx, .rbx, Tbl.SCHEMA_ID); // bucket_p1 for non-records
        try a.callLabel(rtl.buf_free);
        try a.movRegMem(.rax, .r12, Ctx.TBL_FREE);
        try a.movMemReg(.rbx, 0, .rax);
        try a.movMemReg(.r12, Ctx.TBL_FREE, .rbx);
        try a.pop(.rbx);
        try a.bindRawLabel(td_done);
        try a.ret();
    }

    // `dyn_grow(rdi = TableHdr*)`: grows backward-shift hash table (cap = max(8, cap*2))
    if (need_dyn_grow) {
        try a.bindRawLabel(dyn_grow);
        try a.push(.rbx);
        try a.push(.r13);
        try a.push(.r14);
        try a.push(.r15);
        try a.movRegReg(.rbx, .rdi); // hdr
        try a.movRegMem(.r13, .rbx, Tbl.CAP); // old_cap
        const dg_double = try a.label();
        const dg_got_cap = try a.label();
        try a.testRegReg(.r13, .r13);
        try a.jcc(.ne, dg_double);
        try a.movRegImm32(.r14, 8); // initial cap = 8
        try a.jmp(dg_got_cap);
        try a.bindRawLabel(dg_double);
        try a.movRegReg(.r14, .r13);
        try a.shlRegImm8(.r14, 1); // new_cap = old_cap * 2
        try a.bindRawLabel(dg_got_cap);

        // Allocate new_cap * 32 bytes via buf_alloc (stack-slab/BUF_FREE <= 32 KiB, dyn_mmap > 32 KiB)
        try a.movRegReg(.rdi, .r14);
        try a.shlRegImm8(.rdi, 5);
        try a.callLabel(rtl.buf_alloc);
        try a.movRegReg(.r15, .rax); // new_slots
        try a.push(.rdx); // [rsp+8]: new DynNode* (or 0)
        try a.push(.rcx); // [rsp+0]: new bucket_p1 (or 0)

        // Rehash old live entries into new_slots
        try a.movRegMem(.rsi, .rbx, Tbl.DATA_PTR); // old_slots
        const dg_rehash_done = try a.label();
        try a.testRegReg(.rsi, .rsi);
        try a.jcc(.e, dg_rehash_done);
        try a.xorRegReg(.r8, .r8); // i = 0
        try a.leaRegMem(.r9, .r14, -1); // new_mask = new_cap - 1
        const dg_loop = try a.label();
        const dg_next = try a.label();
        try a.bindRawLabel(dg_loop);
        try a.cmpRegReg(.r8, .r13);
        try a.jcc(.ae, dg_rehash_done);
        try a.movRegReg(.rdi, .r8);
        try a.shlRegImm8(.rdi, 5);
        try a.addRegReg(.rdi, .rsi); // &old_slots[i]
        try a.movzxRegMem8(.rax, .rdi, Tbl.SLOT_KTAG);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, dg_next);
        // Probe in new_slots starting at hash & new_mask
        try a.movRegMem32(.rcx, .rdi, Tbl.SLOT_HASH);
        try a.andRegReg(.rcx, .r9);
        const dg_probe = try a.label();
        try a.bindRawLabel(dg_probe);
        try a.movRegReg(.rdx, .rcx);
        try a.shlRegImm8(.rdx, 5);
        try a.addRegReg(.rdx, .r15); // &new_slots[j]
        try a.movzxRegMem8(.r10, .rdx, Tbl.SLOT_KTAG);
        const dg_found_empty = try a.label();
        try a.testRegReg(.r10, .r10);
        try a.jcc(.e, dg_found_empty);
        try a.incReg(.rcx);
        try a.andRegReg(.rcx, .r9);
        try a.jmp(dg_probe);
        try a.bindRawLabel(dg_found_empty);
        // Copy 32-byte slot (4 qwords)
        try a.movRegMem(.rax, .rdi, 0);
        try a.movMemReg(.rdx, 0, .rax);
        try a.movRegMem(.rax, .rdi, 8);
        try a.movMemReg(.rdx, 8, .rax);
        try a.movRegMem(.rax, .rdi, 16);
        try a.movMemReg(.rdx, 16, .rax);
        try a.movRegMem(.rax, .rdi, 24);
        try a.movMemReg(.rdx, 24, .rax);
        try a.bindRawLabel(dg_next);
        try a.incReg(.r8);
        try a.jmp(dg_loop);

        try a.bindRawLabel(dg_rehash_done);
        // Deterministically return old buffer to BUF_FREE or unmap old DynNode
        try a.movRegMem(.rdi, .rbx, Tbl.DATA_PTR);
        try a.movRegMem(.rsi, .rbx, Tbl.DYN_NODE_PTR);
        try a.movRegMem32(.rdx, .rbx, Tbl.SCHEMA_ID);
        try a.callLabel(rtl.buf_free);
        try a.pop(.rcx); // new bucket_p1
        try a.pop(.rdx); // new DynNode*
        try a.movMemReg(.rbx, Tbl.DATA_PTR, .r15);
        try a.movMemReg(.rbx, Tbl.CAP, .r14);
        try a.movMemReg(.rbx, Tbl.DYN_NODE_PTR, .rdx);
        try a.movMemReg32(.rbx, Tbl.SCHEMA_ID, .rcx);
        try a.pop(.r15);
        try a.pop(.r14);
        try a.pop(.r13);
        try a.pop(.rbx);
        try a.ret();
    }

    // `dyn_insert_raw(rdi = TableHdr*, rdx = norm_key, rcx = norm_ktag, r8 = val, r9 = vtag)`
    // Inserts/updates/deletes (with backward-shift erase + BorderInfo update!) in a `.dynamic` table.
    if (need_dyn_insert) {
        try a.bindRawLabel(dyn_insert_raw);
        try a.push(.rbx);
        try a.push(.r13);
        try a.push(.r14);
        try a.push(.r15);
        try a.subRegImm32(.rsp, 48);
        try a.movMemReg(.rsp, 0, .rdi); // hdr
        try a.movMemReg(.rsp, 8, .rdx); // key
        try a.movMemReg(.rsp, 16, .rcx); // ktag
        try a.movMemReg(.rsp, 24, .r8); // val
        try a.movMemReg(.rsp, 32, .r9); // vtag

        try a.movRegReg(.rbx, .rdi);
        // If deleting (vtag == 0) and cap == 0 -> done immediately!
        const di_done = try a.label();
        const di_has_cap = try a.label();
        try a.movRegMem(.rax, .rbx, Tbl.CAP);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.ne, di_has_cap);
        try a.cmpRegImm32(.r9, 0);
        try a.jcc(.e, di_done);
        try a.movRegReg(.rdi, .rbx);
        try a.callLabel(dyn_grow);
        try a.bindRawLabel(di_has_cap);

        // Check load factor >= 75% (count * 4 >= cap * 3) when inserting (vtag != 0)
        const di_no_grow = try a.label();
        try a.movRegMem(.r9, .rsp, 32);
        try a.testRegReg(.r9, .r9);
        try a.jcc(.e, di_no_grow);
        try a.movRegMem(.rax, .rbx, Tbl.LEN_OR_MASK); // count
        try a.shlRegImm8(.rax, 2); // count * 4
        try a.movRegMem(.rcx, .rbx, Tbl.CAP);
        try a.imulRegRegImm32(.rcx, .rcx, 3); // cap * 3
        try a.cmpRegReg(.rax, .rcx);
        try a.jcc(.b, di_no_grow);
        try a.movRegReg(.rdi, .rbx);
        try a.callLabel(dyn_grow);
        try a.bindRawLabel(di_no_grow);

        // Compute hash32 of key -> r14
        try a.movRegMem(.rdx, .rsp, 8);
        try a.movRegMem(.rcx, .rsp, 16);
        try emitHashKey(a);
        try a.movRegReg(.r14, .rax); // hash32

        try a.movRegMem(.r15, .rbx, Tbl.CAP);
        try a.subRegImm32(.r15, 1); // mask = cap - 1
        try a.movRegReg(.r13, .r14);
        try a.andRegReg(.r13, .r15); // idx = hash & mask

        const di_probe = try a.label();
        const di_match = try a.label();
        const di_empty = try a.label();
        const di_probe_next = try a.label();
        try a.bindRawLabel(di_probe);
        try a.movRegMem(.rdi, .rbx, Tbl.DATA_PTR);
        try a.movRegReg(.rax, .r13);
        try a.shlRegImm8(.rax, 5);
        try a.addRegReg(.rdi, .rax); // slot ptr
        try a.movzxRegMem8(.rax, .rdi, Tbl.SLOT_KTAG);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, di_empty);
        try a.cmpRegMem(.rax, .rsp, 16); // ktag == slot.ktag?
        try a.jcc(.ne, di_probe_next);
        try a.movRegMem32(.rcx, .rdi, Tbl.SLOT_HASH);
        try a.cmpRegReg(.rcx, .r14);
        try a.jcc(.ne, di_probe_next);
        // Compare key payload (string -> str_eq, else direct cmp)
        const di_cmp_str = try a.label();
        try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.string));
        try a.jcc(.e, di_cmp_str);
        try a.movRegMem(.rcx, .rdi, Tbl.SLOT_KEY);
        try a.cmpRegMem(.rcx, .rsp, 8);
        try a.jcc(.e, di_match);
        try a.jmp(di_probe_next);
        try a.bindRawLabel(di_cmp_str);
        try a.push(.rdi);
        try a.movRegMem(.rsi, .rsp, 16); // +8 pushed rdi -> [rsp+8]
        try a.movRegMem(.rdi, .rdi, Tbl.SLOT_KEY);
        try a.callLabel(rtl.str_eq);
        try a.pop(.rdi);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.ne, di_match);

        try a.bindRawLabel(di_probe_next);
        try a.incReg(.r13);
        try a.andRegReg(.r13, .r15);
        try a.jmp(di_probe);

        // Existing key matched at slot `rdi`, index `r13`:
        try a.bindRawLabel(di_match);
        try a.movRegMem(.r9, .rsp, 32); // vtag
        if (lay.any_owns_children) {
            const di_no_drop = try a.label();
            try a.movzxRegMem8(.rax, .rbx, Tbl.FLAGS);
            try a.andRegImm32(.rax, Tbl.FLAG_OWNS_CHILDREN);
            try a.jcc(.e, di_no_drop);
            try a.cmpByteMemImm(.rdi, Tbl.SLOT_VTAG, @backingInt(cfg.ValTag.table));
            try a.jcc(.ne, di_no_drop);
            try a.movRegMem(.rax, .rdi, Tbl.SLOT_VAL);
            try a.testRegReg(.rax, .rax);
            try a.jcc(.e, di_no_drop);
            const di_do_drop = try a.label();
            try a.cmpRegImm32(.r9, @backingInt(cfg.ValTag.table));
            try a.jcc(.ne, di_do_drop);
            try a.cmpRegMem(.rax, .rsp, 24);
            try a.jcc(.e, di_no_drop);
            try a.bindRawLabel(di_do_drop);
            try a.push(.rdi);
            try a.push(.r9);
            try a.movRegReg(.rdi, .rax);
            try a.callLabel(rtl.tbl_drop);
            try a.pop(.r9);
            try a.pop(.rdi);
            try a.bindRawLabel(di_no_drop);
        }
        const di_erase = try a.label();
        try a.testRegReg(.r9, .r9);
        try a.jcc(.e, di_erase);
        const di_vm_migrate = try a.label();
        // Overwrite value in place
        try a.movRegMem(.r8, .rsp, 24);
        try a.movMemReg(.rdi, Tbl.SLOT_VAL, .r8);
        try a.movByteMemReg(.rdi, Tbl.SLOT_VTAG, .r9);
        // `src/table.zig:460-511`: even if `key` is already hash-resident, setting
        // `key == asize` (or `asize == 0 && key == 1`) promotes it into the array & migrates!
        try a.movRegMem(.rcx, .rsp, 16); // ktag
        try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, di_done);
        try a.movRegMem(.rsi, .rsp, 8); // key i64
        try a.movRegMem(.rax, .rbx, Tbl.VM_ASIZE);
        const ov_not_eq = try a.label();
        try a.cmpRegReg(.rsi, .rax);
        try a.jcc(.ne, ov_not_eq);
        // Invalidate border_valid, promote existing hash key == asize into array
        try a.movzxRegMem8(.rcx, .rbx, Tbl.FLAGS);
        try a.andRegImm32(.rcx, ~@as(i32, 2));
        try a.movByteMemReg(.rbx, Tbl.FLAGS, .rcx);
        try a.decMemQword(.rbx, Tbl.VM_HASH_COUNT);
        try a.incReg(.rax);
        try a.movMemReg(.rbx, Tbl.VM_ASIZE, .rax);
        try a.jmp(di_vm_migrate);
        try a.bindRawLabel(ov_not_eq);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.ne, di_done);
        try a.cmpRegImm32(.rsi, 1);
        try a.jcc(.ne, di_done);
        // asize == 0 and existing hash key == 1 -> seed [hole, val]
        try a.movzxRegMem8(.rcx, .rbx, Tbl.FLAGS);
        try a.andRegImm32(.rcx, ~@as(i32, 2));
        try a.movByteMemReg(.rbx, Tbl.FLAGS, .rcx);
        try a.decMemQword(.rbx, Tbl.VM_HASH_COUNT);
        try a.movMemImm32(.rbx, Tbl.VM_ASIZE, 2);
        try a.movRegReg(.rdi, .rbx);
        try a.xorRegReg(.rsi, .rsi);
        try a.callLabel(dyn_find_i64);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, di_vm_migrate);
        try a.decMemQword(.rbx, Tbl.VM_HASH_COUNT);
        try a.jmp(di_vm_migrate);

        // G4 Backward-shift erase (ZERO tombstones!)
        try a.bindRawLabel(di_erase);
        // Update BorderInfo and exact VM hash_count (-1 if key is not in 0..VM_ASIZE-1)
        try a.movRegMem(.rax, .rsp, 16);
        const de_dec_hash = try a.label();
        const de_no_b = try a.label();
        try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, de_dec_hash);
        try a.movRegReg(.rdi, .rbx);
        try a.movRegMem(.rsi, .rsp, 8);
        try a.movRegImm32Sx(.rdx, -1);
        try emitBorderDelta(a);
        try a.movRegMem(.rsi, .rsp, 8);
        try a.cmpRegMem(.rsi, .rbx, Tbl.VM_ASIZE);
        try a.jcc(.b, de_no_b); // unsigned 0 <= key < asize -> array slot
        try a.bindRawLabel(de_dec_hash);
        try a.movzxRegMem8(.rax, .rbx, Tbl.FLAGS);
        try a.andRegImm32(.rax, ~@as(i32, 2));
        try a.movByteMemReg(.rbx, Tbl.FLAGS, .rax);
        try a.decMemQword(.rbx, Tbl.VM_HASH_COUNT);
        try a.bindRawLabel(de_no_b);

        // Backward-shift loop: i = r13, j = i, mask = r15, slots = r8
        try a.movRegMem(.r8, .rbx, Tbl.DATA_PTR);
        try a.movRegReg(.r9, .r13); // j = i
        const bs_loop = try a.label();
        const bs_done = try a.label();
        try a.bindRawLabel(bs_loop);
        try a.incReg(.r9);
        try a.andRegReg(.r9, .r15); // j = (j + 1) & mask
        try a.movRegReg(.rsi, .r9);
        try a.shlRegImm8(.rsi, 5);
        try a.addRegReg(.rsi, .r8); // &slots[j]
        try a.movzxRegMem8(.rax, .rsi, Tbl.SLOT_KTAG);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, bs_done);
        // h = slots[j].hash & mask; if ((j - h) & mask) >= ((j - i) & mask): slots[i] = slots[j]; i = j
        try a.movRegMem32(.rcx, .rsi, Tbl.SLOT_HASH);
        try a.andRegReg(.rcx, .r15);
        try a.movRegReg(.rax, .r9);
        try a.subRegReg(.rax, .rcx);
        try a.andRegReg(.rax, .r15); // (j - h) & mask
        try a.movRegReg(.rdx, .r9);
        try a.subRegReg(.rdx, .r13);
        try a.andRegReg(.rdx, .r15); // (j - i) & mask
        try a.cmpRegReg(.rax, .rdx);
        try a.jcc(.b, bs_loop);
        // Move slots[j] -> slots[i]
        try a.movRegReg(.rdi, .r13);
        try a.shlRegImm8(.rdi, 5);
        try a.addRegReg(.rdi, .r8);
        try a.movRegMem(.rax, .rsi, 0);
        try a.movMemReg(.rdi, 0, .rax);
        try a.movRegMem(.rax, .rsi, 8);
        try a.movMemReg(.rdi, 8, .rax);
        try a.movRegMem(.rax, .rsi, 16);
        try a.movMemReg(.rdi, 16, .rax);
        try a.movRegMem(.rax, .rsi, 24);
        try a.movMemReg(.rdi, 24, .rax);
        try a.movRegReg(.r13, .r9); // i = j
        try a.jmp(bs_loop);

        try a.bindRawLabel(bs_done);
        try a.movRegReg(.rdi, .r13);
        try a.shlRegImm8(.rdi, 5);
        try a.addRegReg(.rdi, .r8);
        try a.movByteMemImm(.rdi, Tbl.SLOT_KTAG, 0); // mark empty!
        try a.decMemQword(.rbx, Tbl.LEN_OR_MASK); // count--
        try a.jmp(di_done);

        // Empty slot found at `rdi`: insert if vtag != 0
        try a.bindRawLabel(di_empty);
        try a.movRegMem(.r9, .rsp, 32);
        try a.testRegReg(.r9, .r9);
        try a.jcc(.e, di_done);
        try a.movRegMem(.rdx, .rsp, 8);
        try a.movRegMem(.rcx, .rsp, 16);
        try a.movRegMem(.r8, .rsp, 24);
        try a.movMemReg(.rdi, Tbl.SLOT_KEY, .rdx);
        try a.movMemReg(.rdi, Tbl.SLOT_VAL, .r8);
        try a.movByteMemReg(.rdi, Tbl.SLOT_KTAG, .rcx);
        try a.movByteMemReg(.rdi, Tbl.SLOT_VTAG, .r9);
        try a.movMemReg32(.rdi, Tbl.SLOT_HASH, .r14);
        try a.incMemQword(.rbx, Tbl.LEN_OR_MASK); // count++
        // Update BorderInfo + exact VM array.asize / hash.count() / rehash_threshold (src/table.zig:453-548)
        const di_non_int = try a.label();
        try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, di_non_int);
        try a.movRegReg(.rdi, .rbx);
        try a.movRegMem(.rsi, .rsp, 8);
        try a.movRegImm32(.rdx, 1);
        try emitBorderDelta(a);

        try a.movRegMem(.rsi, .rsp, 8); // key i64
        try a.movRegMem(.rax, .rbx, Tbl.VM_ASIZE);
        // Case 1: unsigned 0 <= key < asize -> array slot
        try a.cmpRegReg(.rsi, .rax);
        try a.jcc(.b, di_done);
        // Case 2: key == asize -> contiguous append (includes asize==0, key==0 -> asize=1)
        const di_not_append = try a.label();
        try a.cmpRegReg(.rsi, .rax);
        try a.jcc(.ne, di_not_append);
        try a.incReg(.rax);
        try a.movMemReg(.rbx, Tbl.VM_ASIZE, .rax);
        try a.jmp(di_vm_migrate);

        // Case 3: asize == 0 and key == 1 -> seed [hole, val] with asize=2, absorb key 0 if present
        try a.bindRawLabel(di_not_append);
        const di_not_seed1 = try a.label();
        try a.testRegReg(.rax, .rax);
        try a.jcc(.ne, di_not_seed1);
        try a.cmpRegImm32(.rsi, 1);
        try a.jcc(.ne, di_not_seed1);
        try a.movMemImm32(.rbx, Tbl.VM_ASIZE, 2);
        try a.movRegReg(.rdi, .rbx);
        try a.xorRegReg(.rsi, .rsi);
        try a.callLabel(dyn_find_i64);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, di_vm_migrate);
        try a.decMemQword(.rbx, Tbl.VM_HASH_COUNT);
        try a.jmp(di_vm_migrate);

        // Case 4: non-contiguous int key -> check rehash_threshold
        try a.bindRawLabel(di_not_seed1);
        try a.movRegMem(.r8, .rbx, Tbl.VM_HASH_COUNT);
        try a.movRegMem(.r9, .rbx, Tbl.VM_REHASH_THRESH);
        const di_th_ok = try a.label();
        try a.testRegReg(.r9, .r9);
        try a.jcc(.ne, di_th_ok);
        try a.movRegImm32(.r9, 4);
        try a.bindRawLabel(di_th_ok);
        try a.leaRegMem(.rcx, .r8, 1); // hash_count + 1
        try a.cmpRegReg(.rcx, .r9);
        try a.jcc(.b, di_non_int); // below threshold -> hash_count++

        // Rehash triggered: computeArraySize(BORDER_BINS, BORDER_SMALL) -> r14=opt, r13=a_at_opt
        try a.movRegMem32(.rdi, .rbx, Tbl.BORDER_SMALL); // na_total
        try a.movRegReg(.r8, .rdi);
        try a.shlRegImm8(.r8, 1);
        try a.addRegReg(.r8, .rdi); // na_total * 3
        try a.xorRegReg(.rcx, .rcx); // i = 0
        try a.movRegImm32(.r9, 1); // twotoi = 1
        try a.xorRegReg(.r15, .r15); // a = 0
        try a.xorRegReg(.r14, .r14); // opt = 0
        try a.xorRegReg(.r13, .r13); // a_at_opt = 0
        const rh_lp = try a.label();
        const rh_dn = try a.label();
        try a.bindRawLabel(rh_lp);
        try a.cmpRegImm32(.rcx, 31);
        try a.jcc(.a, rh_dn);
        try a.cmpRegReg(.r9, .r8);
        try a.jcc(.a, rh_dn);
        try a.loadRegMemSib(.rax, .rbx, .rcx, 4, false, Tbl.BORDER_BINS);
        try a.addRegReg(.r15, .rax);
        const rh_skip = try a.label();
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, rh_skip);
        try a.movRegReg(.rdx, .r15);
        try a.shlRegImm8(.rdx, 1);
        try a.addRegReg(.rdx, .r15); // a * 3
        try a.cmpRegReg(.r9, .rdx);
        try a.jcc(.a, rh_skip);
        try a.movRegReg(.r14, .r9);
        try a.movRegReg(.r13, .r15);
        try a.bindRawLabel(rh_skip);
        try a.incReg(.rcx);
        try a.shlRegImm8(.r9, 1);
        try a.jmp(rh_lp);

        try a.bindRawLabel(rh_dn);
        // Compare opt (r14) vs old_asize
        const rh_grew = try a.label();
        try a.cmpRegMem(.r14, .rbx, Tbl.VM_ASIZE);
        try a.jcc(.a, rh_grew);
        // Did not grow: rehash_thresh = max(hash_count * 2, 4); hash_count += 1
        try a.movRegMem(.rax, .rbx, Tbl.VM_HASH_COUNT);
        try a.shlRegImm8(.rax, 1);
        const rh_ng_ok = try a.label();
        try a.cmpRegImm32(.rax, 4);
        try a.jcc(.ae, rh_ng_ok);
        try a.movRegImm32(.rax, 4);
        try a.bindRawLabel(rh_ng_ok);
        try a.movMemReg(.rbx, Tbl.VM_REHASH_THRESH, .rax);
        try a.incMemQword(.rbx, Tbl.VM_HASH_COUNT);
        try a.jmp(di_done);

        try a.bindRawLabel(rh_grew);
        // opt > old_asize: key is in [rsp + 8], total live (incl key) = LEN_OR_MASK, keys in [0, opt) = r13
        try a.movMemReg(.rbx, Tbl.VM_ASIZE, .r14);
        try a.movRegMem(.rsi, .rsp, 8);
        const rh_not_in = try a.label();
        try a.cmpRegReg(.rsi, .r14);
        try a.jcc(.ae, rh_not_in);
        // Subcase 4a: 0 <= key < opt -> key already counted in r13
        try a.movRegMem(.rax, .rbx, Tbl.LEN_OR_MASK);
        try a.subRegReg(.rax, .r13);
        try a.movMemReg(.rbx, Tbl.VM_HASH_COUNT, .rax);
        try a.shlRegImm8(.rax, 1);
        const rh_4a_ok = try a.label();
        try a.cmpRegImm32(.rax, 4);
        try a.jcc(.ae, rh_4a_ok);
        try a.movRegImm32(.rax, 4);
        try a.bindRawLabel(rh_4a_ok);
        try a.movMemReg(.rbx, Tbl.VM_REHASH_THRESH, .rax);
        try a.jmp(di_done);

        try a.bindRawLabel(rh_not_in);
        // hash_before = LEN_OR_MASK - 1 - r13; thresh = max(hash_before * 2, 4)
        try a.movRegMem(.r8, .rbx, Tbl.LEN_OR_MASK);
        try a.subRegImm32(.r8, 1);
        try a.subRegReg(.r8, .r13);
        try a.movRegReg(.rax, .r8);
        try a.shlRegImm8(.rax, 1);
        const rh_4bc_ok = try a.label();
        try a.cmpRegImm32(.rax, 4);
        try a.jcc(.ae, rh_4bc_ok);
        try a.movRegImm32(.rax, 4);
        try a.bindRawLabel(rh_4bc_ok);
        try a.movMemReg(.rbx, Tbl.VM_REHASH_THRESH, .rax);
        // Subcase 4b: key == opt -> asize = opt + 1, hash_count = hash_before, migrateFromHash
        const rh_4c = try a.label();
        try a.cmpRegReg(.rsi, .r14);
        try a.jcc(.ne, rh_4c);
        try a.movMemReg(.rbx, Tbl.VM_HASH_COUNT, .r8);
        try a.incReg(.r14);
        try a.movMemReg(.rbx, Tbl.VM_ASIZE, .r14);
        try a.jmp(di_vm_migrate);
        // Subcase 4c: key < 0 or key > opt -> hash_count = hash_before + 1
        try a.bindRawLabel(rh_4c);
        try a.incReg(.r8);
        try a.movMemReg(.rbx, Tbl.VM_HASH_COUNT, .r8);
        try a.jmp(di_done);

        try a.bindRawLabel(di_vm_migrate);
        try a.movRegReg(.rdi, .rbx);
        try a.movRegMem(.rsi, .rbx, Tbl.VM_ASIZE);
        try a.callLabel(dyn_find_i64);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, di_done);
        try a.decMemQword(.rbx, Tbl.VM_HASH_COUNT);
        try a.incMemQword(.rbx, Tbl.VM_ASIZE);
        try a.jmp(di_vm_migrate);

        try a.bindRawLabel(di_non_int);
        try a.movzxRegMem8(.rax, .rbx, Tbl.FLAGS);
        try a.andRegImm32(.rax, ~@as(i32, 2));
        try a.movByteMemReg(.rbx, Tbl.FLAGS, .rax);
        try a.incMemQword(.rbx, Tbl.VM_HASH_COUNT);

        try a.bindRawLabel(di_done);
        try a.addRegImm32(.rsp, 48);
        try a.pop(.r15);
        try a.pop(.r14);
        try a.pop(.r13);
        try a.pop(.rbx);
        try a.ret();
    }

    // `dyn_find_i64(rdi = TableHdr*, rsi = i64 key) -> rax = 1 if present else 0`
    if (need_dyn_find) {
        try a.bindRawLabel(dyn_find_i64);
        const df_no = try a.label();
        const df_yes = try a.label();
        try a.movRegMem(.r11, .rdi, Tbl.CAP);
        try a.testRegReg(.r11, .r11);
        try a.jcc(.e, df_no);
        try a.movRegReg(.rdx, .rsi);
        try a.movRegImm32(.rcx, @backingInt(cfg.ValTag.int));
        try emitHashKey(a); // eax = hash32
        try a.movRegReg(.r9, .rax);
        try a.subRegImm32(.r11, 1); // mask
        try a.movRegReg(.r8, .r9);
        try a.andRegReg(.r8, .r11); // idx
        try a.movRegMem(.rcx, .rdi, Tbl.DATA_PTR);
        const df_lp = try a.label();
        const df_nxt = try a.label();
        try a.bindRawLabel(df_lp);
        try a.movRegReg(.rdx, .r8);
        try a.shlRegImm8(.rdx, 5);
        try a.addRegReg(.rdx, .rcx);
        try a.movzxRegMem8(.rax, .rdx, Tbl.SLOT_KTAG);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, df_no);
        try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, df_nxt);
        try a.cmpRegMem(.rsi, .rdx, Tbl.SLOT_KEY);
        try a.jcc(.e, df_yes);
        try a.bindRawLabel(df_nxt);
        try a.incReg(.r8);
        try a.andRegReg(.r8, .r11);
        try a.jmp(df_lp);
        try a.bindRawLabel(df_yes);
        try a.movRegImm32(.rax, 1);
        try a.ret();
        try a.bindRawLabel(df_no);
        try a.xorRegReg(.rax, .rax);
        try a.ret();
    }

    // `tbl_promote_dyn(rdi = TableHdr*)`: promotes `.bool_1bit`/`.bool_2bit`/`.bool_1byte`/`.dense_i64`/`.dense_f64`/`.boxed9` in-place to `.dynamic`!
    if (need_tbl_promote) {
        try a.bindRawLabel(rtl.tbl_promote_dyn);
        try a.push(.rbx);
        try a.push(.r13);
        try a.push(.r14);
        try a.push(.r15);
        try a.subRegImm32(.rsp, 72);
        try a.movRegReg(.rbx, .rdi); // hdr
        try a.movzxRegMem8(.r13, .rbx, Tbl.KIND); // old kind
        try a.movRegMem(.r14, .rbx, Tbl.LEN_OR_MASK); // old len
        try a.movRegMem(.r15, .rbx, Tbl.DATA_PTR); // old data_ptr
        try a.movRegMem(.rax, .rbx, Tbl.AUX_PTR); // old tags_ptr (for boxed9)
        try a.movMemReg(.rsp, 0, .rax);
        try a.movRegMem(.rax, .rbx, Tbl.DYN_NODE_PTR); // old dyn node
        try a.movMemReg(.rsp, 8, .rax);
        try a.movRegMem(.rax, .rbx, Tbl.CAP);
        try a.movMemReg(.rsp, 16, .rax);
        try a.movRegMem32(.rax, .rbx, Tbl.SCHEMA_ID);
        try a.movMemReg(.rsp, 32, .rax);
        // F3: Preserve exact VM array/hash split history for tracked 3-state bool tables!
        try a.movzxRegMem8(.rdx, .rbx, Tbl.FLAGS);
        try a.movMemReg(.rsp, 40, .rdx); // old flags
        try a.movRegMem(.rax, .rbx, Tbl.VM_ASIZE);
        try a.movMemReg(.rsp, 48, .rax);
        try a.movRegMem(.rax, .rbx, Tbl.VM_HASH_COUNT);
        try a.movMemReg(.rsp, 56, .rax);
        try a.movRegMem(.rax, .rbx, Tbl.VM_REHASH_THRESH);
        try a.movMemReg(.rsp, 64, .rax);

        // Preserve `FLAG_OWNS_CHILDREN | FLAG_WANTS_LEN`, zero the header in place, and set kind = .dynamic
        try a.andRegImm32(.rdx, Tbl.FLAG_OWNS_CHILDREN | Tbl.FLAG_WANTS_LEN);
        try a.movRegReg(.rdi, .rbx);
        try a.movRegImm32(.rcx, Tbl.HEAP_HDR_SIZE / 8);
        try a.xorRegReg(.rax, .rax);
        try a.repStosq();
        try a.movByteMemImm(.rbx, Tbl.KIND, @backingInt(layout.TableKind.dynamic));
        try a.movByteMemReg(.rbx, Tbl.FLAGS, .rdx);

        // Re-insert all elements `1..limit` from old buffer into `rbx`
        const pr_done = try a.label();
        try a.testRegReg(.r15, .r15);
        try a.jcc(.e, pr_done);
        // For boxed9, scan up to old_cap; for dense kinds (incl. bool_1bit/bool_2bit/bool_1byte),
        // `old_len` (`LEN_OR_MASK`) is exact length (hole-free) or upper bound on highest key (3-state).
        // Clamp `r14` to `old_cap` for safety.
        const pr_use_len = try a.label();
        try a.cmpRegImm32(.r13, @backingInt(layout.TableKind.boxed9));
        try a.jcc(.ne, pr_use_len);
        try a.movRegMem(.r14, .rsp, 16); // old_cap
        try a.bindRawLabel(pr_use_len);
        const pr_cap_ok = try a.label();
        try a.cmpRegMem(.r14, .rsp, 16);
        try a.jcc(.be, pr_cap_ok);
        try a.movRegMem(.r14, .rsp, 16);
        try a.bindRawLabel(pr_cap_ok);

        try a.xorRegReg(.rax, .rax); // idx0 = 0 (key = idx0 + 1)
        try a.movMemReg(.rsp, 24, .rax);
        const pr_lp = try a.label();
        const pr_next = try a.label();
        try a.bindRawLabel(pr_lp);
        try a.movRegMem(.rcx, .rsp, 24);
        try a.cmpRegReg(.rcx, .r14);
        try a.jcc(.ae, pr_done);

        const pr_b1 = try a.label();
        const pr_b2 = try a.label();
        const pr_b8 = try a.label();
        const pr_i64 = try a.label();
        const pr_f64 = try a.label();
        const pr_b9 = try a.label();
        const pr_ins = try a.label();
        try a.cmpRegImm32(.r13, @backingInt(layout.TableKind.bool_1bit));
        try a.jcc(.e, pr_b1);
        try a.cmpRegImm32(.r13, @backingInt(layout.TableKind.bool_2bit));
        try a.jcc(.e, pr_b2);
        try a.cmpRegImm32(.r13, @backingInt(layout.TableKind.bool_1byte));
        try a.jcc(.e, pr_b8);
        try a.cmpRegImm32(.r13, @backingInt(layout.TableKind.dense_i64));
        try a.jcc(.e, pr_i64);
        try a.cmpRegImm32(.r13, @backingInt(layout.TableKind.dense_f64));
        try a.jcc(.e, pr_f64);
        try a.jmp(pr_b9);

        try a.bindRawLabel(pr_b1);
        try a.xorRegReg(.r8, .r8);
        try a.btMemReg(.r15, 0, .rcx);
        try a.setcc(.b, .r8); // CF -> 0/1
        try a.movRegImm32(.r9, @backingInt(cfg.ValTag.boolean));
        try a.jmp(pr_ins);

        try a.bindRawLabel(pr_b2);
        try a.movRegReg(.rax, .rcx);
        try a.shrRegImm8(.rax, 5); // word idx
        try a.loadRegMemSib(.r8, .r15, .rax, 8, false, 0);
        try a.movRegReg(.rdx, .rcx);
        try a.andRegImm32(.rdx, 31);
        try a.shlRegImm8(.rdx, 1);
        try a.push(.rcx);
        try a.movRegReg(.rcx, .rdx);
        try a.shrRegCl(.r8);
        try a.pop(.rcx);
        try a.andRegImm32(.r8, 3);
        try a.testRegReg(.r8, .r8);
        try a.jcc(.e, pr_next); // 0 == nil
        try a.subRegImm32(.r8, 1); // 1->false(0), 2->true(1)
        try a.movRegImm32(.r9, @backingInt(cfg.ValTag.boolean));
        try a.jmp(pr_ins);

        try a.bindRawLabel(pr_b8);
        try a.loadRegMemSib(.r8, .r15, .rcx, 1, false, 0);
        try a.testRegReg(.r8, .r8);
        try a.jcc(.e, pr_next); // 0 == nil
        try a.subRegImm32(.r8, 1); // 1->false(0), 2->true(1)
        try a.movRegImm32(.r9, @backingInt(cfg.ValTag.boolean));
        try a.jmp(pr_ins);

        try a.bindRawLabel(pr_i64);
        try a.loadRegMemSib(.r8, .r15, .rcx, 8, false, 0);
        try a.movRegImm32(.r9, @backingInt(cfg.ValTag.int));
        try a.jmp(pr_ins);

        try a.bindRawLabel(pr_f64);
        try a.loadRegMemSib(.r8, .r15, .rcx, 8, false, 0);
        try a.movRegImm32(.r9, @backingInt(cfg.ValTag.float));
        try a.jmp(pr_ins);

        try a.bindRawLabel(pr_b9);
        try a.movRegMem(.rsi, .rsp, 0); // old tags_ptr
        try a.loadRegMemSib(.r9, .rsi, .rcx, 1, false, 0);
        try a.testRegReg(.r9, .r9);
        try a.jcc(.e, pr_next);
        try a.loadRegMemSib(.r8, .r15, .rcx, 8, false, 0);

        try a.bindRawLabel(pr_ins);
        try a.movRegReg(.rdi, .rbx);
        try a.leaRegMem(.rdx, .rcx, 1); // 1-based key
        try a.movRegImm32(.rcx, @backingInt(cfg.ValTag.int));
        try a.callLabel(dyn_insert_raw);

        try a.bindRawLabel(pr_next);
        try a.incMemQword(.rsp, 24);
        try a.jmp(pr_lp);

        try a.bindRawLabel(pr_done);
        // F3: If the source table tracked exact VM border state (FLAG_TRACK_BORDER),
        // restore its exact VM_ASIZE / VM_HASH_COUNT / VM_REHASH_THRESH so in-place
        // promotion never alters the VM's array/hash split history (BORDER_BINS and
        // BORDER_SMALL were already rebuilt cleanly during re-insertion).
        const pr_keep_vm = try a.label();
        try a.movRegMem(.rax, .rsp, 40);
        try a.testRegImm32(.rax, Tbl.FLAG_TRACK_BORDER);
        try a.jcc(.e, pr_keep_vm);
        try a.movRegMem(.rax, .rsp, 48);
        try a.movMemReg(.rbx, Tbl.VM_ASIZE, .rax);
        try a.movRegMem(.rax, .rsp, 56);
        try a.movMemReg(.rbx, Tbl.VM_HASH_COUNT, .rax);
        try a.movRegMem(.rax, .rsp, 64);
        try a.movMemReg(.rbx, Tbl.VM_REHASH_THRESH, .rax);
        try a.movzxRegMem8(.rax, .rbx, Tbl.FLAGS);
        try a.andRegImm32(.rax, ~@as(i32, Tbl.FLAG_BORDER_VALID));
        try a.movByteMemReg(.rbx, Tbl.FLAGS, .rax);
        try a.bindRawLabel(pr_keep_vm);
        try a.movRegReg(.rdi, .r15); // old data_ptr
        try a.movRegMem(.rsi, .rsp, 8); // old dyn_node
        try a.movRegMem(.rdx, .rsp, 32); // old bucket_p1
        try a.callLabel(rtl.buf_free);
        try a.addRegImm32(.rsp, 72);
        try a.pop(.r15);
        try a.pop(.r14);
        try a.pop(.r13);
        try a.pop(.rbx);
        try a.ret();
    }

    // `tbl_get(rdi = tbl_val, rsi = tbl_tag, rdx = key_val, rcx = key_tag) -> rax = val, rdx = tag, r8 = 0 ok / 1 bad_target`
    if (need_tbl_get) {
        try a.bindRawLabel(rtl.tbl_get);
        const tg_bad = try a.label();
        const tg_nil = try a.label();
        // `u_proof` refuses every lookup that could name a string method, so what is left is nil.
        try a.cmpRegImm32(.rsi, @backingInt(cfg.ValTag.string));
        try a.jcc(.e, tg_nil);
        try a.cmpRegImm32(.rsi, @backingInt(cfg.ValTag.table));
        try a.jcc(.ne, tg_bad);
        try a.testRegReg(.rdi, .rdi);
        try a.jcc(.e, tg_bad);

        // Normalize key (nil / NaN key on get returns nil cleanly in Lua!)
        try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.nil));
        try a.jcc(.e, tg_nil);
        try emitNormalizeKey(a, k_min63, k_max63, tg_nil);

        // Dispatch on TableKind byte `[rdi + Tbl.KIND]`
        try a.movzxRegMem8(.rax, .rdi, Tbl.KIND);
        const tg_b1 = try a.label();
        const tg_b2 = try a.label();
        const tg_b8 = try a.label();
        const tg_di64 = try a.label();
        const tg_df64 = try a.label();
        const tg_b9 = try a.label();
        const tg_rec = try a.label();
        const tg_dyn = try a.label();

        try a.cmpRegImm32(.rax, @backingInt(layout.TableKind.dynamic));
        try a.jcc(.e, tg_dyn);
        try a.cmpRegImm32(.rax, @backingInt(layout.TableKind.dense_i64));
        try a.jcc(.e, tg_di64);
        try a.cmpRegImm32(.rax, @backingInt(layout.TableKind.dense_f64));
        try a.jcc(.e, tg_df64);
        try a.cmpRegImm32(.rax, @backingInt(layout.TableKind.bool_1bit));
        try a.jcc(.e, tg_b1);
        try a.cmpRegImm32(.rax, @backingInt(layout.TableKind.bool_2bit));
        try a.jcc(.e, tg_b2);
        try a.cmpRegImm32(.rax, @backingInt(layout.TableKind.bool_1byte));
        try a.jcc(.e, tg_b8);
        try a.cmpRegImm32(.rax, @backingInt(layout.TableKind.record));
        try a.jcc(.e, tg_rec);
        try a.jmp(tg_b9);

        // `.dense_i64` get
        try a.bindRawLabel(tg_di64);
        try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, tg_nil);
        try a.cmpRegImm32(.rdx, 1);
        try a.jcc(.l, tg_nil);
        try a.cmpRegMem(.rdx, .rdi, Tbl.LEN_OR_MASK);
        try a.jcc(.g, tg_nil);
        try a.movRegMem(.rsi, .rdi, Tbl.DATA_PTR);
        try a.loadRegMemSib(.rax, .rsi, .rdx, 8, false, -8);
        try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.int));
        try a.xorRegReg(.r8, .r8);
        try a.ret();

        // `.dense_f64` get
        try a.bindRawLabel(tg_df64);
        try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, tg_nil);
        try a.cmpRegImm32(.rdx, 1);
        try a.jcc(.l, tg_nil);
        try a.cmpRegMem(.rdx, .rdi, Tbl.LEN_OR_MASK);
        try a.jcc(.g, tg_nil);
        try a.movRegMem(.rsi, .rdi, Tbl.DATA_PTR);
        try a.loadRegMemSib(.rax, .rsi, .rdx, 8, false, -8);
        try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.float));
        try a.xorRegReg(.r8, .r8);
        try a.ret();

        // B3 `.bool_1bit` get (0.125 B/elem, hole-free 1..LEN_OR_MASK)
        try a.bindRawLabel(tg_b1);
        try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, tg_nil);
        try a.cmpRegImm32(.rdx, 1);
        try a.jcc(.l, tg_nil);
        try a.cmpRegMem(.rdx, .rdi, Tbl.LEN_OR_MASK);
        try a.jcc(.g, tg_nil);
        try a.movRegMem(.rsi, .rdi, Tbl.DATA_PTR);
        try a.subRegImm32(.rdx, 1);
        try a.xorRegReg(.rax, .rax);
        try a.btMemReg(.rsi, 0, .rdx);
        try a.setcc(.b, .rax);
        try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.boolean));
        try a.xorRegReg(.r8, .r8);
        try a.ret();

        // B1 `.bool_2bit` get (0.25 B/elem: 00=nil, 01=false, 10=true)
        try a.bindRawLabel(tg_b2);
        try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, tg_nil);
        try a.cmpRegImm32(.rdx, 1);
        try a.jcc(.l, tg_nil);
        try a.cmpRegMem(.rdx, .rdi, Tbl.CAP);
        try a.jcc(.g, tg_nil);
        try a.movRegMem(.rsi, .rdi, Tbl.DATA_PTR);
        try a.subRegImm32(.rdx, 1);
        try a.movRegReg(.rcx, .rdx);
        try a.shrRegImm8(.rdx, 5); // word index
        try a.loadRegMemSib(.rax, .rsi, .rdx, 8, false, 0);
        try a.andRegImm32(.rcx, 31);
        try a.shlRegImm8(.rcx, 1);
        try a.shrRegCl(.rax);
        try a.andRegImm32(.rax, 3);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, tg_nil);
        try a.subRegImm32(.rax, 1);
        try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.boolean));
        try a.xorRegReg(.r8, .r8);
        try a.ret();

        // B2 `.bool_1byte` get (1 B/elem: 0=nil, 1=false, 2=true)
        try a.bindRawLabel(tg_b8);
        try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, tg_nil);
        try a.cmpRegImm32(.rdx, 1);
        try a.jcc(.l, tg_nil);
        try a.cmpRegMem(.rdx, .rdi, Tbl.CAP);
        try a.jcc(.g, tg_nil);
        try a.movRegMem(.rsi, .rdi, Tbl.DATA_PTR);
        try a.loadRegMemSib(.rax, .rsi, .rdx, 1, false, -1);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, tg_nil);
        try a.subRegImm32(.rax, 1);
        try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.boolean));
        try a.xorRegReg(.r8, .r8);
        try a.ret();

        // `.boxed9` get
        try a.bindRawLabel(tg_b9);
        try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, tg_nil);
        try a.cmpRegImm32(.rdx, 1);
        try a.jcc(.l, tg_nil);
        try a.cmpRegMem(.rdx, .rdi, Tbl.CAP);
        try a.jcc(.g, tg_nil);
        try a.movRegMem(.rsi, .rdi, Tbl.AUX_PTR); // tags_ptr
        try a.loadRegMemSib(.r9, .rsi, .rdx, 1, false, -1);
        try a.testRegReg(.r9, .r9);
        try a.jcc(.e, tg_nil);
        try a.movRegMem(.rsi, .rdi, Tbl.DATA_PTR); // vals_ptr
        try a.loadRegMemSib(.rax, .rsi, .rdx, 8, false, -8);
        try a.movRegReg(.rdx, .r9);
        try a.xorRegReg(.r8, .r8);
        try a.ret();

        // `.record` get (PIC lookup over schema fields when accessed dynamically)
        try a.bindRawLabel(tg_rec);
        try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.string));
        try a.jcc(.ne, tg_nil);
        if (lay.schemas.len > 0) {
            try a.push(.rbx);
            try a.push(.r13);
            try a.movRegReg(.rbx, .rdi); // rec ptr
            try a.movRegReg(.r13, .rdx); // key StrObj*
            try a.movRegMem32(.rax, .rbx, Tbl.SCHEMA_ID);
            for (lay.schemas) |sc| {
                const nxt_sc = try a.label();
                try a.cmpRegImm32(.rax, @intCast(sc.id));
                try a.jcc(.ne, nxt_sc);
                for (sc.field_strs, 0..) |fstr_id, fi| {
                    const nxt_f = try a.label();
                    const hit_f = try a.label();
                    try a.leaRip(.rsi, rtl.str_labels[fstr_id]);
                    try a.cmpRegReg(.r13, .rsi);
                    try a.jcc(.e, hit_f);
                    try a.movRegReg(.rdi, .r13);
                    try a.callLabel(rtl.str_eq);
                    try a.testRegReg(.rax, .rax);
                    try a.jcc(.e, nxt_f);
                    try a.bindRawLabel(hit_f);
                    // Presence is tracked directly by `recFieldTagOff(fi) != 0`
                    try a.movRegMem(.rdx, .rbx, Tbl.recFieldTagOff(@intCast(fi)));
                    const rec_nil = try a.label();
                    try a.testRegReg(.rdx, .rdx);
                    try a.jcc(.e, rec_nil);
                    try a.movRegMem(.rax, .rbx, Tbl.recFieldPayloadOff(@intCast(fi)));
                    try a.xorRegReg(.r8, .r8);
                    try a.pop(.r13);
                    try a.pop(.rbx);
                    try a.ret();
                    try a.bindRawLabel(rec_nil);
                    try a.pop(.r13);
                    try a.pop(.rbx);
                    try a.jmp(tg_nil);
                    try a.bindRawLabel(nxt_f);
                }
                try a.pop(.r13);
                try a.pop(.rbx);
                try a.jmp(tg_nil);
                try a.bindRawLabel(nxt_sc);
            }
            try a.pop(.r13);
            try a.pop(.rbx);
        }
        try a.jmp(tg_nil);

        // `.dynamic` get
        try a.bindRawLabel(tg_dyn);
        try a.movRegMem(.r11, .rdi, Tbl.CAP);
        try a.testRegReg(.r11, .r11);
        try a.jcc(.e, tg_nil);
        try a.push(.rbx);
        try a.push(.r13);
        try a.push(.r14);
        try a.push(.r15);
        try a.movRegReg(.rbx, .rdi); // hdr
        try a.movRegReg(.r13, .rdx); // key
        try a.movRegReg(.r15, .rcx); // ktag
        try emitHashKey(a);
        try a.movRegReg(.r14, .rax); // hash32
        try a.movRegMem(.r11, .rbx, Tbl.CAP);
        try a.subRegImm32(.r11, 1); // mask
        try a.movRegReg(.r8, .r14);
        try a.andRegReg(.r8, .r11); // idx
        const td_lp = try a.label();
        const td_nxt = try a.label();
        const td_hit = try a.label();
        const td_miss = try a.label();
        try a.bindRawLabel(td_lp);
        try a.movRegMem(.rdi, .rbx, Tbl.DATA_PTR);
        try a.movRegReg(.rax, .r8);
        try a.shlRegImm8(.rax, 5);
        try a.addRegReg(.rdi, .rax);
        try a.movzxRegMem8(.rax, .rdi, Tbl.SLOT_KTAG);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, td_miss);
        try a.cmpRegReg(.rax, .r15);
        try a.jcc(.ne, td_nxt);
        try a.movRegMem32(.rcx, .rdi, Tbl.SLOT_HASH);
        try a.cmpRegReg(.rcx, .r14);
        try a.jcc(.ne, td_nxt);
        const td_str = try a.label();
        try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.string));
        try a.jcc(.e, td_str);
        try a.cmpRegMem(.r13, .rdi, Tbl.SLOT_KEY);
        try a.jcc(.e, td_hit);
        try a.jmp(td_nxt);
        try a.bindRawLabel(td_str);
        try a.push(.rdi);
        try a.push(.r8);
        try a.push(.r11);
        try a.movRegMem(.rdi, .rdi, Tbl.SLOT_KEY);
        try a.movRegReg(.rsi, .r13);
        try a.callLabel(rtl.str_eq);
        try a.pop(.r11);
        try a.pop(.r8);
        try a.pop(.rdi);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.ne, td_hit);
        try a.bindRawLabel(td_nxt);
        try a.incReg(.r8);
        try a.andRegReg(.r8, .r11);
        try a.jmp(td_lp);

        try a.bindRawLabel(td_hit);
        try a.movRegMem(.rax, .rdi, Tbl.SLOT_VAL);
        try a.movzxRegMem8(.rdx, .rdi, Tbl.SLOT_VTAG);
        try a.xorRegReg(.r8, .r8);
        try a.pop(.r15);
        try a.pop(.r14);
        try a.pop(.r13);
        try a.pop(.rbx);
        try a.ret();

        try a.bindRawLabel(td_miss);
        try a.pop(.r15);
        try a.pop(.r14);
        try a.pop(.r13);
        try a.pop(.rbx);
        try a.jmp(tg_nil);

        try a.bindRawLabel(tg_nil);
        try a.xorRegReg(.rax, .rax);
        try a.xorRegReg(.rdx, .rdx);
        try a.xorRegReg(.r8, .r8);
        try a.ret();

        try a.bindRawLabel(tg_bad);
        try a.movRegImm32(.r8, 1);
        try a.ret();
    }

    // `tbl_set(rdi = tbl_val, rsi = tbl_tag, rdx = key_val, rcx = key_tag, r8 = val, r9 = vtag)`
    // -> `rax = 0 ok / 1 bad_target / 2 nil_key / 3 nan_key`
    if (need_tbl_set) {
        try a.bindRawLabel(rtl.tbl_set);
        const ts_bad_target = try a.label();
        const ts_nil_key = try a.label();
        const ts_nan_key = try a.label();
        const ts_ok = try a.label();
        try a.cmpRegImm32(.rsi, @backingInt(cfg.ValTag.table));
        try a.jcc(.ne, ts_bad_target);
        try a.testRegReg(.rdi, .rdi);
        try a.jcc(.e, ts_bad_target);
        try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.nil));
        try a.jcc(.e, ts_nil_key);
        try emitNormalizeKey(a, k_min63, k_max63, ts_nan_key);

        try a.movzxRegMem8(.rax, .rdi, Tbl.KIND);
        const ts_dyn = try a.label();
        const ts_di64 = try a.label();
        const ts_df64 = try a.label();
        const ts_b1 = try a.label();
        const ts_b2 = try a.label();
        const ts_b8 = try a.label();
        const ts_b9 = try a.label();
        const ts_promote = try a.label();

        try a.cmpRegImm32(.rax, @backingInt(layout.TableKind.dynamic));
        try a.jcc(.e, ts_dyn);
        try a.cmpRegImm32(.rax, @backingInt(layout.TableKind.dense_i64));
        try a.jcc(.e, ts_di64);
        try a.cmpRegImm32(.rax, @backingInt(layout.TableKind.dense_f64));
        try a.jcc(.e, ts_df64);
        try a.cmpRegImm32(.rax, @backingInt(layout.TableKind.boxed9));
        try a.jcc(.e, ts_b9);
        try a.cmpRegImm32(.rax, @backingInt(layout.TableKind.bool_1bit));
        try a.jcc(.e, ts_b1);
        try a.cmpRegImm32(.rax, @backingInt(layout.TableKind.bool_2bit));
        try a.jcc(.e, ts_b2);
        try a.cmpRegImm32(.rax, @backingInt(layout.TableKind.bool_1byte));
        try a.jcc(.e, ts_b8);
        const ts_rec = try a.label();
        try a.cmpRegImm32(.rax, @backingInt(layout.TableKind.record));
        try a.jcc(.e, ts_rec);
        try a.jmp(ts_promote);

        // `.record` dynamic set (only reachable if someone dynamically sets a record field)
        try a.bindRawLabel(ts_rec);
        if (lay.schemas.len > 0) {
            try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.string));
            try a.jcc(.ne, ts_ok);
            try a.push(.rbx);
            try a.push(.r13);
            try a.push(.r14);
            try a.push(.r15);
            try a.movRegReg(.rbx, .rdi);
            try a.movRegReg(.r13, .rdx);
            try a.movRegReg(.r14, .r8);
            try a.movRegReg(.r15, .r9);
            try a.movRegMem32(.rax, .rbx, Tbl.SCHEMA_ID);
            for (lay.schemas) |sc| {
                const nxt_sc = try a.label();
                try a.cmpRegImm32(.rax, @intCast(sc.id));
                try a.jcc(.ne, nxt_sc);
                for (sc.field_strs, 0..) |fstr_id, fi| {
                    const nxt_f = try a.label();
                    const hit_f = try a.label();
                    try a.leaRip(.rsi, rtl.str_labels[fstr_id]);
                    try a.cmpRegReg(.r13, .rsi);
                    try a.jcc(.e, hit_f);
                    try a.movRegReg(.rdi, .r13);
                    try a.callLabel(rtl.str_eq);
                    try a.testRegReg(.rax, .rax);
                    try a.jcc(.e, nxt_f);
                    try a.bindRawLabel(hit_f);
                    if (lay.any_owns_children) {
                        const tr_no_drop = try a.label();
                        try a.movzxRegMem8(.rax, .rbx, Tbl.FLAGS);
                        try a.andRegImm32(.rax, Tbl.FLAG_OWNS_CHILDREN);
                        try a.jcc(.e, tr_no_drop);
                        try a.cmpQwordMemImm8(.rbx, Tbl.recFieldTagOff(@intCast(fi)), @backingInt(cfg.ValTag.table));
                        try a.jcc(.ne, tr_no_drop);
                        try a.movRegMem(.rdi, .rbx, Tbl.recFieldPayloadOff(@intCast(fi)));
                        try a.testRegReg(.rdi, .rdi);
                        try a.jcc(.e, tr_no_drop);
                        const tr_do_drop = try a.label();
                        try a.cmpRegImm32(.r15, @backingInt(cfg.ValTag.table));
                        try a.jcc(.ne, tr_do_drop);
                        try a.cmpRegReg(.rdi, .r14);
                        try a.jcc(.e, tr_no_drop);
                        try a.bindRawLabel(tr_do_drop);
                        try a.callLabel(rtl.tbl_drop);
                        try a.bindRawLabel(tr_no_drop);
                    }
                    try a.movMemReg(.rbx, Tbl.recFieldPayloadOff(@intCast(fi)), .r14);
                    try a.movMemReg(.rbx, Tbl.recFieldTagOff(@intCast(fi)), .r15);
                    try a.pop(.r15);
                    try a.pop(.r14);
                    try a.pop(.r13);
                    try a.pop(.rbx);
                    try a.jmp(ts_ok);
                    try a.bindRawLabel(nxt_f);
                }
                try a.bindRawLabel(nxt_sc);
            }
            try a.pop(.r15);
            try a.pop(.r14);
            try a.pop(.r13);
            try a.pop(.rbx);
        }
        try a.jmp(ts_ok);

        // `.dense_i64` set (demotes empty tables with positive dense key <= 4096 to `.boxed9`; otherwise promotes to `.dynamic`)
        const d8_fallback = try a.label();
        try a.bindRawLabel(ts_di64);
        try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, ts_promote);
        try a.cmpRegImm32(.rdx, 1);
        try a.jcc(.l, ts_promote);
        try a.cmpRegImm32(.r9, @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, d8_fallback);
        try a.movRegMem(.rax, .rdi, Tbl.LEN_OR_MASK);
        try a.incReg(.rax); // len + 1
        try a.cmpRegReg(.rdx, .rax);
        try a.jcc(.g, d8_fallback);
        const d8_write = try a.label();
        try a.bindRawLabel(d8_write);
        // Grow dense 8-byte buffer if rdx > cap
        const d8_has_cap = try a.label();
        try a.cmpRegMem(.rdx, .rdi, Tbl.CAP);
        try a.jcc(.be, d8_has_cap);
        try a.push(.rbx);
        try a.push(.r13);
        try a.push(.r14);
        try a.push(.r15);
        try a.movRegReg(.rbx, .rdi);
        try a.movRegReg(.r13, .rdx);
        try a.movRegReg(.r14, .r8);
        // new_cap = max(16, cap * 2, rdx)
        try a.movRegMem(.r15, .rbx, Tbl.CAP);
        try a.shlRegImm8(.r15, 1);
        const d8_c1 = try a.label();
        try a.cmpRegImm32(.r15, 16);
        try a.jcc(.ae, d8_c1);
        try a.movRegImm32(.r15, 16);
        try a.bindRawLabel(d8_c1);
        const d8_c2 = try a.label();
        try a.cmpRegReg(.r15, .r13);
        try a.jcc(.ae, d8_c2);
        try a.movRegReg(.r15, .r13);
        try a.bindRawLabel(d8_c2);
        // Jump straight to 1 full 4 KiB page (512 elems) once exceeding the 16-elem arena slab!
        const d8_pg_ok = try a.label();
        try a.cmpRegImm32(.r15, 16);
        try a.jcc(.be, d8_pg_ok);
        try a.cmpRegImm32(.r15, 512);
        try a.jcc(.ae, d8_pg_ok);
        try a.movRegImm32(.r15, 512);
        try a.bindRawLabel(d8_pg_ok);
        const d8_sz_ok = try a.label();
        try a.movRegImm64(.rcx, @as(i64, 1) << 37);
        try a.cmpRegReg(.r15, .rcx);
        try a.jcc(.b, d8_sz_ok);
        try a.movRegImm64(.rdi, @as(i64, 1) << 41); // trigger OOM in dyn_mmap
        try a.callLabel(rtl.dyn_mmap);
        try a.bindRawLabel(d8_sz_ok);
        try a.movRegReg(.rsi, .r15);
        try a.shlRegImm8(.rsi, 3); // * 8 bytes
        const d8_no_mremap = try a.label();
        const d8_grow_done = try a.label();
        try a.movRegMem(.rdi, .rbx, Tbl.DYN_NODE_PTR);
        try a.testRegReg(.rdi, .rdi);
        try a.jcc(.e, d8_no_mremap);
        // Already mmap-backed -> zero-copy in-place/page-table mremap (no memcpy, no munmap, no 2x RSS spike!)
        try a.callLabel(rtl.dyn_mremap);
        try a.movMemReg(.rbx, Tbl.DATA_PTR, .rax);
        try a.movMemReg(.rbx, Tbl.CAP, .r15);
        try a.jmp(d8_grow_done);
        try a.bindRawLabel(d8_no_mremap);
        try a.movRegReg(.rdi, .rsi);
        try a.callLabel(rtl.buf_alloc);
        try a.push(.rax); // [rsp+16]: new_ptr
        try a.push(.rdx); // [rsp+8]: new_node
        try a.push(.rcx); // [rsp+0]: new_bucket_p1
        try a.movRegMem(.rsi, .rbx, Tbl.DATA_PTR);
        const d8_nc = try a.label();
        try a.testRegReg(.rsi, .rsi);
        try a.jcc(.e, d8_nc);
        try a.movRegMem(.rcx, .rbx, Tbl.LEN_OR_MASK);
        try a.movRegReg(.rdi, .rax);
        try a.repMovsq();
        try a.movRegMem(.rdi, .rbx, Tbl.DATA_PTR);
        try a.movRegMem(.rsi, .rbx, Tbl.DYN_NODE_PTR);
        try a.movRegMem32(.rdx, .rbx, Tbl.SCHEMA_ID);
        try a.callLabel(rtl.buf_free);
        try a.bindRawLabel(d8_nc);
        try a.pop(.rcx);
        try a.pop(.rdx);
        try a.pop(.rax);
        try a.movMemReg(.rbx, Tbl.DATA_PTR, .rax);
        try a.movMemReg(.rbx, Tbl.CAP, .r15);
        try a.movMemReg(.rbx, Tbl.DYN_NODE_PTR, .rdx);
        try a.movMemReg32(.rbx, Tbl.SCHEMA_ID, .rcx);
        try a.bindRawLabel(d8_grow_done);
        try a.movRegReg(.rdi, .rbx);
        try a.movRegReg(.rdx, .r13);
        try a.movRegReg(.r8, .r14);
        try a.pop(.r15);
        try a.pop(.r14);
        try a.pop(.r13);
        try a.pop(.rbx);
        try a.bindRawLabel(d8_has_cap);
        try a.movRegMem(.rsi, .rdi, Tbl.DATA_PTR);
        try a.storeMemSibReg(.rsi, .rdx, 8, -8, .r8);
        // Update len = max(len, rdx)
        try a.cmpRegMem(.rdx, .rdi, Tbl.LEN_OR_MASK);
        try a.jcc(.be, ts_ok);
        try a.movMemReg(.rdi, Tbl.LEN_OR_MASK, .rdx);
        try a.jmp(ts_ok);

        // `.dense_f64` set
        try a.bindRawLabel(ts_df64);
        try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, ts_promote);
        try a.cmpRegImm32(.rdx, 1);
        try a.jcc(.l, ts_promote);
        try a.cmpRegImm32(.r9, @backingInt(cfg.ValTag.float));
        try a.jcc(.ne, d8_fallback);
        try a.movRegMem(.rax, .rdi, Tbl.LEN_OR_MASK);
        try a.incReg(.rax);
        try a.cmpRegReg(.rdx, .rax);
        try a.jcc(.g, d8_fallback);
        try a.jmp(d8_write);

        // `.dense_i64`/`.dense_f64` fallback on hole, mixed value tag, or nil write:
        // 1. Empty table receiving key == 1 with float/int -> flip 1 byte in-place to `.dense_f64`/`.dense_i64`!
        // 2. Empty table receiving positive key <= 4096 -> flip in-place to `.boxed9`!
        // 3. Non-empty table receiving positive key <= max(4096, len*2) -> promote in-place to `.boxed9` (9 B/elem)!
        // 4. Sparse large jump -> promote to `.dynamic` hash table.
        try a.bindRawLabel(d8_fallback);
        const d8_nonempty = try a.label();
        try a.cmpQwordMemImm8(.rdi, Tbl.LEN_OR_MASK, 0);
        try a.jcc(.ne, d8_nonempty);
        try a.cmpQwordMemImm8(.rdi, Tbl.DATA_PTR, 0);
        try a.jcc(.ne, d8_nonempty);
        // Empty dense table: check 1-byte flip dense_i64 <-> dense_f64 on key == 1
        const d8_emp_b9 = try a.label();
        try a.cmpRegImm32(.rdx, 1);
        try a.jcc(.ne, d8_emp_b9);
        const d8_chk_f2i = try a.label();
        try a.cmpRegImm32(.r9, @backingInt(cfg.ValTag.float));
        try a.jcc(.ne, d8_chk_f2i);
        try a.cmpByteMemImm(.rdi, Tbl.KIND, @backingInt(layout.TableKind.dense_i64));
        try a.jcc(.ne, d8_emp_b9);
        try a.movByteMemImm(.rdi, Tbl.KIND, @backingInt(layout.TableKind.dense_f64));
        try a.jmp(d8_write);
        try a.bindRawLabel(d8_chk_f2i);
        try a.cmpRegImm32(.r9, @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, d8_emp_b9);
        try a.cmpByteMemImm(.rdi, Tbl.KIND, @backingInt(layout.TableKind.dense_f64));
        try a.jcc(.ne, d8_emp_b9);
        try a.movByteMemImm(.rdi, Tbl.KIND, @backingInt(layout.TableKind.dense_i64));
        try a.jmp(d8_write);
        try a.bindRawLabel(d8_emp_b9);
        try a.cmpRegImm32(.rdx, 4096);
        try a.jcc(.g, ts_promote);
        try a.movByteMemImm(.rdi, Tbl.KIND, @backingInt(layout.TableKind.boxed9));
        try a.movzxRegMem8(.rax, .rdi, Tbl.FLAGS);
        try a.testRegImm32(.rax, Tbl.FLAG_WANTS_LEN);
        try a.jcc(.e, ts_b9);
        try a.orRegImm32(.rax, Tbl.FLAG_TRACK_BORDER);
        try a.movByteMemReg(.rdi, Tbl.FLAGS, .rax);
        try a.jmp(ts_b9);

        // Non-empty `.dense_i64`/`.dense_f64`: promote in-place to `.boxed9` if dense-compatible!
        try a.bindRawLabel(d8_nonempty);
        const d8_b9_ok = try a.label();
        try a.movRegImm64(.rax, 0x80000000);
        try a.cmpRegReg(.rdx, .rax);
        try a.jcc(.ae, ts_promote);
        try a.cmpRegImm32(.rdx, 4096);
        try a.jcc(.be, d8_b9_ok);
        try a.movRegMem(.rax, .rdi, Tbl.LEN_OR_MASK);
        try a.shlRegImm8(.rax, 1);
        try a.cmpRegReg(.rdx, .rax);
        try a.jcc(.a, ts_promote);
        try a.bindRawLabel(d8_b9_ok);
        // Promote `.dense_i64`/`.dense_f64` -> `.boxed9` in-place (preserving exact VM border state).
        try a.push(.rbx);
        try a.push(.r13);
        try a.push(.r14);
        try a.push(.r15);
        try a.push(.rdx); // [rsp+16] = key
        try a.push(.r8); //  [rsp+8]  = val
        try a.push(.r9); //  [rsp+0]  = vtag
        try a.movRegReg(.rbx, .rdi); // hdr
        try a.movRegMem(.r13, .rbx, Tbl.LEN_OR_MASK); // old_len
        // new_cap = max(16, old_cap, key) rounded up to multiple of 8
        try a.movRegMem(.r15, .rbx, Tbl.CAP);
        const d8p_c0 = try a.label();
        try a.cmpRegImm32(.r15, 16);
        try a.jcc(.ae, d8p_c0);
        try a.movRegImm32(.r15, 16);
        try a.bindRawLabel(d8p_c0);
        const d8p_c1 = try a.label();
        try a.cmpRegReg(.r15, .rdx);
        try a.jcc(.ae, d8p_c1);
        try a.shlRegImm8(.r15, 1);
        const d8p_c2 = try a.label();
        try a.cmpRegReg(.r15, .rdx);
        try a.jcc(.ae, d8p_c2);
        try a.movRegReg(.r15, .rdx);
        try a.bindRawLabel(d8p_c2);
        try a.bindRawLabel(d8p_c1);
        try a.addRegImm32(.r15, 7);
        try a.andRegImm32(.r15, -8);
        // Allocate new_cap * 9 bytes via buf_alloc
        try a.movRegReg(.rdi, .r15);
        try a.shlRegImm8(.rdi, 3);
        try a.addRegReg(.rdi, .r15);
        try a.callLabel(rtl.buf_alloc); // rax = new_vals, rdx = new_node, rcx = new_bucket_p1
        try a.push(.rax); // [rsp+16] = new_vals
        try a.push(.rdx); // [rsp+8]  = new_node
        try a.push(.rcx); // [rsp+0]  = new_bucket_p1
        // r14 = new_tags = new_vals + new_cap * 8
        try a.movRegReg(.r14, .r15);
        try a.shlRegImm8(.r14, 3);
        try a.addRegReg(.r14, .rax);
        const d8p_nocopy = try a.label();
        try a.testRegReg(.r13, .r13);
        try a.jcc(.e, d8p_nocopy);
        try a.movRegMem(.rsi, .rbx, Tbl.DATA_PTR);
        try a.testRegReg(.rsi, .rsi);
        try a.jcc(.e, d8p_nocopy);
        try a.movRegReg(.rdi, .rax);
        try a.movRegReg(.rcx, .r13);
        try a.repMovsq();
        // Fill old_len tag bytes at new_tags (r14) with old_vtag (int or float)
        try a.movRegImm32(.rax, @backingInt(cfg.ValTag.int));
        const d8p_tag_ok = try a.label();
        try a.cmpByteMemImm(.rbx, Tbl.KIND, @backingInt(layout.TableKind.dense_i64));
        try a.jcc(.e, d8p_tag_ok);
        try a.movRegImm32(.rax, @backingInt(cfg.ValTag.float));
        try a.bindRawLabel(d8p_tag_ok);
        try a.movRegImm64(.rdx, 0x0101010101010101);
        try a.imulRegReg(.rax, .rdx);
        try a.movRegReg(.rdi, .r14);
        try a.movRegReg(.rcx, .r13);
        try a.shrRegImm8(.rcx, 3);
        try a.repStosq();
        try a.movRegReg(.rcx, .r13);
        try a.andRegImm32(.rcx, 7);
        const d8p_tail_lp = try a.label();
        const d8p_tail_dn = try a.label();
        try a.bindRawLabel(d8p_tail_lp);
        try a.testRegReg(.rcx, .rcx);
        try a.jcc(.e, d8p_tail_dn);
        try a.movByteMemReg(.rdi, 0, .rax);
        try a.incReg(.rdi);
        try a.subRegImm32(.rcx, 1);
        try a.jmp(d8p_tail_lp);
        try a.bindRawLabel(d8p_tail_dn);
        try a.bindRawLabel(d8p_nocopy);
        // Free old 8B buffer
        try a.movRegMem(.rdi, .rbx, Tbl.DATA_PTR);
        try a.movRegMem(.rsi, .rbx, Tbl.DYN_NODE_PTR);
        try a.movRegMem32(.rdx, .rbx, Tbl.SCHEMA_ID);
        try a.callLabel(rtl.buf_free);
        try a.pop(.rcx); // new_bucket_p1
        try a.pop(.rdx); // new_node
        try a.pop(.rax); // new_vals
        try a.movByteMemImm(.rbx, Tbl.KIND, @backingInt(layout.TableKind.boxed9));
        try a.movMemReg(.rbx, Tbl.DATA_PTR, .rax);
        try a.movMemReg(.rbx, Tbl.AUX_PTR, .r14);
        try a.movMemReg(.rbx, Tbl.CAP, .r15);
        try a.movMemReg(.rbx, Tbl.DYN_NODE_PTR, .rdx);
        try a.movMemReg32(.rbx, Tbl.SCHEMA_ID, .rcx);
        // Initialize exact VM border tracking for contiguous 1..old_len if FLAG_WANTS_LEN
        const d8p_no_len = try a.label();
        try a.movzxRegMem8(.rax, .rbx, Tbl.FLAGS);
        try a.testRegImm32(.rax, Tbl.FLAG_WANTS_LEN);
        try a.jcc(.e, d8p_no_len);
        try a.orRegImm32(.rax, Tbl.FLAG_TRACK_BORDER | Tbl.FLAG_BINS_DIRTY);
        try a.andRegImm32(.rax, ~@as(i32, Tbl.FLAG_BORDER_VALID));
        try a.movByteMemReg(.rbx, Tbl.FLAGS, .rax);
        try a.movMemImm32(.rbx, Tbl.VM_HASH_COUNT, 0);
        try a.movMemImm32(.rbx, Tbl.VM_REHASH_THRESH, 0);
        try a.movMemImm32(.rbx, Tbl.BOOL_SEEN_MASK, 0);
        const d8p_asize_z = try a.label();
        try a.movMemImm32(.rbx, Tbl.VM_ASIZE, 0);
        try a.testRegReg(.r13, .r13);
        try a.jcc(.e, d8p_asize_z);
        try a.leaRegMem(.rax, .r13, 1);
        try a.movMemReg(.rbx, Tbl.VM_ASIZE, .rax);
        try a.bindRawLabel(d8p_asize_z);
        try a.bindRawLabel(d8p_no_len);
        try a.pop(.r9);
        try a.pop(.r8);
        try a.pop(.rdx);
        try a.movRegReg(.rdi, .rbx);
        try a.pop(.r15);
        try a.pop(.r14);
        try a.pop(.r13);
        try a.pop(.rbx);
        try a.movRegImm32(.rcx, @backingInt(cfg.ValTag.int));
        try a.jmp(ts_b9);

        // `.boxed9` set (9 B/elem: vals[cap]*8 + tags[cap]*1 in one contiguous allocation, handles holes/nil/mixed!)
        try a.bindRawLabel(ts_b9);
        try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, ts_promote);
        try a.cmpRegImm32(.rdx, 1);
        try a.jcc(.l, ts_promote);
        const b9_has_cap = try a.label();
        try a.cmpRegMem(.rdx, .rdi, Tbl.CAP);
        try a.jcc(.be, b9_has_cap);
        // Writing nil past cap is a no-op!
        try a.testRegReg(.r9, .r9);
        try a.jcc(.e, ts_ok);
        // Sparse jump promotion guard: keep dense/sequential/histogram (<= 4096 or <= len+1 or <= len*2) in `.boxed9`,
        // promote truly sparse large jumps (e.g. `t[50000] = 1` on empty/reset table) directly to `.dynamic` (256 B)
        // so stale `CAP` from an earlier loop round can never ratchet up O(N) on 1-key sparse tables!
        const b9_grow_ok = try a.label();
        try a.cmpRegImm32(.rdx, 4096);
        try a.jcc(.be, b9_grow_ok);
        try a.movRegMem(.rax, .rdi, Tbl.LEN_OR_MASK);
        try a.incReg(.rax);
        try a.cmpRegReg(.rdx, .rax);
        try a.jcc(.be, b9_grow_ok);
        try a.movRegMem(.rax, .rdi, Tbl.LEN_OR_MASK);
        try a.shlRegImm8(.rax, 1);
        try a.cmpRegReg(.rdx, .rax);
        try a.jcc(.a, ts_promote);
        try a.bindRawLabel(b9_grow_ok);
        try a.push(.rdi);
        try a.push(.rdx);
        try a.push(.r8);
        try a.push(.r9);
        try a.movRegMem(.rsi, .rdi, Tbl.CAP);
        try a.shlRegImm8(.rsi, 1);
        const b9_gc = try a.label();
        try a.cmpRegReg(.rsi, .rdx);
        try a.jcc(.ae, b9_gc);
        try a.movRegReg(.rsi, .rdx);
        try a.bindRawLabel(b9_gc);
        try a.movRegImm32(.rdx, layout.TableKind.boxed9.reserveMode());
        try a.movRegImm32(.rcx, @backingInt(layout.TableKind.boxed9));
        try a.callLabel(rtl.dense_reserve);
        try a.pop(.r9);
        try a.pop(.r8);
        try a.pop(.rdx);
        try a.pop(.rdi);
        try a.bindRawLabel(b9_has_cap);
        try a.movRegMem(.rsi, .rdi, Tbl.AUX_PTR);
        try a.loadRegMemSib(.r10, .rsi, .rdx, 1, false, -1); // old_tag
        if (lay.any_owns_children) {
            const b9_no_drop = try a.label();
            const b9_do_drop = try a.label();
            try a.movzxRegMem8(.rax, .rdi, Tbl.FLAGS);
            try a.testRegImm32(.rax, Tbl.FLAG_OWNS_CHILDREN);
            try a.jcc(.e, b9_no_drop);
            try a.cmpRegImm32(.r10, @backingInt(cfg.ValTag.table));
            try a.jcc(.ne, b9_no_drop);
            try a.movRegMem(.rsi, .rdi, Tbl.DATA_PTR);
            try a.loadRegMemSib(.rax, .rsi, .rdx, 8, false, -8);
            try a.testRegReg(.rax, .rax);
            try a.jcc(.e, b9_no_drop);
            try a.cmpRegImm32(.r9, @backingInt(cfg.ValTag.table));
            try a.jcc(.ne, b9_do_drop);
            try a.cmpRegReg(.rax, .r8);
            try a.jcc(.e, b9_no_drop);
            try a.bindRawLabel(b9_do_drop);
            try a.push(.rdi);
            try a.push(.rdx);
            try a.push(.r8);
            try a.push(.r9);
            try a.push(.r10);
            try a.movRegReg(.rdi, .rax);
            try a.callLabel(rtl.tbl_drop);
            try a.pop(.r10);
            try a.pop(.r9);
            try a.pop(.r8);
            try a.pop(.rdx);
            try a.pop(.rdi);
            try a.bindRawLabel(b9_no_drop);
        }
        try a.movRegMem(.rsi, .rdi, Tbl.DATA_PTR);
        try a.storeMemSibReg(.rsi, .rdx, 8, -8, .r8);
        try a.movRegMem(.rsi, .rdi, Tbl.AUX_PTR);
        try a.storeMemSibReg(.rsi, .rdx, 1, -1, .r9);
        const b9_chk_bd = try a.label();
        try a.testRegReg(.r9, .r9);
        try a.jcc(.e, b9_chk_bd);
        try a.cmpRegMem(.rdx, .rdi, Tbl.LEN_OR_MASK);
        try a.jcc(.be, b9_chk_bd);
        try a.movMemReg(.rdi, Tbl.LEN_OR_MASK, .rdx);
        try a.bindRawLabel(b9_chk_bd);
        try a.movzxRegMem8(.rax, .rdi, Tbl.FLAGS);
        try a.testRegImm32(.rax, Tbl.FLAG_TRACK_BORDER);
        try a.jcc(.e, ts_ok);
        try a.xorRegReg(.rcx, .rcx);
        try a.testRegReg(.r10, .r10);
        try a.setcc(.ne, .rcx);
        try a.xorRegReg(.rax, .rax);
        try a.testRegReg(.r9, .r9);
        try a.setcc(.ne, .rax);
        try a.subRegReg(.rax, .rcx);
        const b9_call_tb = try a.label();
        try a.testRegReg(.rax, .rax);
        try a.jcc(.ne, b9_call_tb);
        try a.testRegReg(.r9, .r9);
        try a.jcc(.e, ts_ok);
        try a.movRegMem(.rcx, .rdi, Tbl.VM_ASIZE);
        try a.cmpRegReg(.rdx, .rcx);
        try a.jcc(.e, b9_call_tb);
        try a.testRegReg(.rcx, .rcx);
        try a.jcc(.ne, ts_ok);
        try a.cmpRegImm32(.rdx, 1);
        try a.jcc(.ne, ts_ok);
        try a.bindRawLabel(b9_call_tb);
        try a.movRegReg(.rsi, .rdx);
        try a.movRegReg(.rdx, .rax);
        try a.callLabel(bool_track_border);
        try a.jmp(ts_ok);

        // B3 `.bool_1bit` set (0.125 B/elem, hole-free 1..LEN_OR_MASK; promotes on hole/nil/non-bool)
        try a.bindRawLabel(ts_b1);
        try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, ts_promote);
        try a.cmpRegImm32(.r9, @backingInt(cfg.ValTag.boolean));
        try a.jcc(.ne, ts_promote);
        try a.cmpRegImm32(.rdx, 1);
        try a.jcc(.l, ts_promote);
        try a.movRegMem(.rax, .rdi, Tbl.LEN_OR_MASK);
        try a.incReg(.rax);
        try a.cmpRegReg(.rdx, .rax);
        try a.jcc(.g, ts_promote);
        const b1_has_cap = try a.label();
        try a.cmpRegMem(.rdx, .rdi, Tbl.CAP);
        try a.jcc(.be, b1_has_cap);
        // Grow via dense_reserve(hdr, max(cap*2, key), mode=2, kind=bool_1bit)
        try a.push(.rdi);
        try a.push(.rdx);
        try a.push(.r8);
        try a.movRegMem(.rsi, .rdi, Tbl.CAP);
        try a.shlRegImm8(.rsi, 1);
        const b1_gc = try a.label();
        try a.cmpRegReg(.rsi, .rdx);
        try a.jcc(.ae, b1_gc);
        try a.movRegReg(.rsi, .rdx);
        try a.bindRawLabel(b1_gc);
        try a.movRegImm32(.rdx, layout.TableKind.bool_1bit.reserveMode());
        try a.movRegImm32(.rcx, @backingInt(layout.TableKind.bool_1bit));
        try a.callLabel(rtl.dense_reserve);
        try a.pop(.r8);
        try a.pop(.rdx);
        try a.pop(.rdi);
        try a.bindRawLabel(b1_has_cap);
        try a.movRegMem(.rsi, .rdi, Tbl.DATA_PTR);
        try a.leaRegMem(.rax, .rdx, -1); // 0-based bit index
        const b1_clr = try a.label();
        const b1_len = try a.label();
        try a.testRegReg(.r8, .r8);
        try a.jcc(.e, b1_clr);
        try a.btsMemReg(.rsi, 0, .rax);
        try a.jmp(b1_len);
        try a.bindRawLabel(b1_clr);
        try a.btrMemReg(.rsi, 0, .rax);
        try a.bindRawLabel(b1_len);
        try a.cmpRegMem(.rdx, .rdi, Tbl.LEN_OR_MASK);
        try a.jcc(.be, ts_ok);
        try a.movMemReg(.rdi, Tbl.LEN_OR_MASK, .rdx);
        try a.jmp(ts_ok);

        // B1 `.bool_2bit` set (0.25 B/elem: 00=nil, 01=false, 10=true; B6 border tracking when FLAG_TRACK_BORDER)
        try a.bindRawLabel(ts_b2);
        try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, ts_promote);
        const b2_val_ok = try a.label();
        try a.cmpRegImm32(.r9, @backingInt(cfg.ValTag.boolean));
        try a.jcc(.e, b2_val_ok);
        try a.cmpRegImm32(.r9, @backingInt(cfg.ValTag.nil));
        try a.jcc(.e, b2_val_ok);
        try a.jmp(ts_promote);
        try a.bindRawLabel(b2_val_ok);
        try a.cmpRegImm32(.rdx, 1);
        try a.jcc(.l, ts_promote);
        const b2_has_cap = try a.label();
        try a.cmpRegMem(.rdx, .rdi, Tbl.CAP);
        try a.jcc(.be, b2_has_cap);
        // If writing nil past CAP, element is already absent (nil -> nil is a no-op!)
        try a.testRegReg(.r9, .r9);
        try a.jcc(.e, ts_ok);
        // Pathological non-contiguous sparse key (> 16M elems): promote to hash `.dynamic`
        const b2_grow_ok = try a.label();
        try a.cmpRegImm32(.rdx, 1 << 24);
        try a.jcc(.be, b2_grow_ok);
        try a.movRegMem(.rax, .rdi, Tbl.LEN_OR_MASK);
        try a.incReg(.rax);
        try a.cmpRegReg(.rdx, .rax);
        try a.jcc(.g, ts_promote);
        try a.bindRawLabel(b2_grow_ok);
        try a.push(.rdi);
        try a.push(.rdx);
        try a.push(.r8);
        try a.push(.r9);
        try a.movRegMem(.rsi, .rdi, Tbl.CAP);
        try a.shlRegImm8(.rsi, 1);
        const b2_gc = try a.label();
        try a.cmpRegReg(.rsi, .rdx);
        try a.jcc(.ae, b2_gc);
        try a.movRegReg(.rsi, .rdx);
        try a.bindRawLabel(b2_gc);
        try a.movRegImm32(.rdx, layout.TableKind.bool_2bit.reserveMode());
        try a.movRegImm32(.rcx, @backingInt(layout.TableKind.bool_2bit));
        try a.callLabel(rtl.dense_reserve);
        try a.pop(.r9);
        try a.pop(.r8);
        try a.pop(.rdx);
        try a.pop(.rdi);
        try a.bindRawLabel(b2_has_cap);
        // Compute new_state in r8 (0=nil, 1=false, 2=true)
        const b2_ns_ready = try a.label();
        try a.testRegReg(.r9, .r9);
        try a.jcc(.ne, b2_ns_ready);
        try a.xorRegReg(.r8, .r8);
        try a.jmp(b2_ns_ready);
        // Wait: adjust non-nil bool 0/1 -> 1/2
        // Do branchlessly: if r9 != 0, new_state = (r8 & 1) + 1; else 0
        try a.bindRawLabel(b2_ns_ready);
        const b2_store = try a.label();
        try a.testRegReg(.r9, .r9);
        try a.jcc(.e, b2_store);
        try a.andRegImm32(.r8, 1);
        try a.addRegImm32(.r8, 1);
        try a.bindRawLabel(b2_store);
        // Read word & old 2-bit state; write new 2-bit state
        try a.movRegMem(.rsi, .rdi, Tbl.DATA_PTR);
        try a.leaRegMem(.r10, .rdx, -1); // idx0
        try a.movRegReg(.r11, .r10);
        try a.shrRegImm8(.r11, 5); // word index
        try a.movRegReg(.rcx, .r10);
        try a.andRegImm32(.rcx, 31);
        try a.shlRegImm8(.rcx, 1); // shift = (idx0 & 31) * 2
        try a.loadRegMemSib(.rax, .rsi, .r11, 8, false, 0); // old word
        // Extract old_state into r10 (0/1/2)
        try a.movRegReg(.r10, .rax);
        try a.shrRegCl(.r10);
        try a.andRegImm32(.r10, 3);
        // Clear 2 bits and OR new_state << cl
        try a.movRegImm32(.r9, 3);
        try a.shlRegCl(.r9);
        try a.notReg(.r9);
        try a.andRegReg(.rax, .r9);
        try a.movRegReg(.r9, .r8);
        try a.shlRegCl(.r9);
        try a.orRegReg(.rax, .r9);
        try a.storeMemSibReg(.rsi, .r11, 8, 0, .rax);
        // Update LEN_OR_MASK = max(LEN_OR_MASK, key) when storing non-nil
        const b2_chk_bd = try a.label();
        try a.testRegReg(.r8, .r8);
        try a.jcc(.e, b2_chk_bd);
        try a.cmpRegMem(.rdx, .rdi, Tbl.LEN_OR_MASK);
        try a.jcc(.be, b2_chk_bd);
        try a.movMemReg(.rdi, Tbl.LEN_OR_MASK, .rdx);
        try a.bindRawLabel(b2_chk_bd);
        // If FLAG_TRACK_BORDER is set and presence changed (was_p != now_p), call bool_track_border!
        try a.movzxRegMem8(.rax, .rdi, Tbl.FLAGS);
        try a.testRegImm32(.rax, Tbl.FLAG_TRACK_BORDER);
        try a.jcc(.e, ts_ok);
        // was_p = (r10 != 0), now_p = (r8 != 0)
        try a.xorRegReg(.rcx, .rcx);
        try a.testRegReg(.r10, .r10);
        try a.setcc(.ne, .rcx);
        try a.xorRegReg(.rax, .rax);
        try a.testRegReg(.r8, .r8);
        try a.setcc(.ne, .rax);
        try a.subRegReg(.rax, .rcx); // delta = now_p - was_p (-1, 0, +1)
        const b2_call_tb = try a.label();
        try a.testRegReg(.rax, .rax);
        try a.jcc(.ne, b2_call_tb);
        // F2 (`src/table.zig:460-511`): overwriting a non-nil hash key at `key == VM_ASIZE`
        // (or `VM_ASIZE == 0 && key == 1`) still appends into the array and migrates!
        try a.testRegReg(.r8, .r8);
        try a.jcc(.e, ts_ok);
        try a.movRegMem(.rcx, .rdi, Tbl.VM_ASIZE);
        try a.cmpRegReg(.rdx, .rcx);
        try a.jcc(.e, b2_call_tb);
        try a.testRegReg(.rcx, .rcx);
        try a.jcc(.ne, ts_ok);
        try a.cmpRegImm32(.rdx, 1);
        try a.jcc(.ne, ts_ok);
        try a.bindRawLabel(b2_call_tb);
        // bool_track_border(rdi = hdr, rsi = key, rdx = delta (-1, 0, +1))
        try a.movRegReg(.rsi, .rdx);
        try a.movRegReg(.rdx, .rax);
        try a.callLabel(bool_track_border);
        try a.jmp(ts_ok);

        // B2 `.bool_1byte` set (1 B/elem: 0=nil, 1=false, 2=true; B6 border tracking when FLAG_TRACK_BORDER)
        try a.bindRawLabel(ts_b8);
        try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, ts_promote);
        const b8_val_ok = try a.label();
        try a.cmpRegImm32(.r9, @backingInt(cfg.ValTag.boolean));
        try a.jcc(.e, b8_val_ok);
        try a.cmpRegImm32(.r9, @backingInt(cfg.ValTag.nil));
        try a.jcc(.e, b8_val_ok);
        try a.jmp(ts_promote);
        try a.bindRawLabel(b8_val_ok);
        try a.cmpRegImm32(.rdx, 1);
        try a.jcc(.l, ts_promote);
        const b8_has_cap = try a.label();
        try a.cmpRegMem(.rdx, .rdi, Tbl.CAP);
        try a.jcc(.be, b8_has_cap);
        try a.testRegReg(.r9, .r9);
        try a.jcc(.e, ts_ok);
        const b8_grow_ok = try a.label();
        try a.cmpRegImm32(.rdx, 1 << 24);
        try a.jcc(.be, b8_grow_ok);
        try a.movRegMem(.rax, .rdi, Tbl.LEN_OR_MASK);
        try a.incReg(.rax);
        try a.cmpRegReg(.rdx, .rax);
        try a.jcc(.g, ts_promote);
        try a.bindRawLabel(b8_grow_ok);
        try a.push(.rdi);
        try a.push(.rdx);
        try a.push(.r8);
        try a.push(.r9);
        try a.movRegMem(.rsi, .rdi, Tbl.CAP);
        try a.shlRegImm8(.rsi, 1);
        const b8_gc = try a.label();
        try a.cmpRegReg(.rsi, .rdx);
        try a.jcc(.ae, b8_gc);
        try a.movRegReg(.rsi, .rdx);
        try a.bindRawLabel(b8_gc);
        try a.movRegImm32(.rdx, layout.TableKind.bool_1byte.reserveMode());
        try a.movRegImm32(.rcx, @backingInt(layout.TableKind.bool_1byte));
        try a.callLabel(rtl.dense_reserve);
        try a.pop(.r9);
        try a.pop(.r8);
        try a.pop(.rdx);
        try a.pop(.rdi);
        try a.bindRawLabel(b8_has_cap);
        const b8_nil_v = try a.label();
        const b8_val_ready = try a.label();
        try a.testRegReg(.r9, .r9);
        try a.jcc(.e, b8_nil_v);
        try a.andRegImm32(.r8, 1);
        try a.addRegImm32(.r8, 1);
        try a.jmp(b8_val_ready);
        try a.bindRawLabel(b8_nil_v);
        try a.xorRegReg(.r8, .r8);
        try a.bindRawLabel(b8_val_ready);
        try a.movRegMem(.rsi, .rdi, Tbl.DATA_PTR);
        try a.loadRegMemSib(.r10, .rsi, .rdx, 1, false, -1); // old_state
        try a.storeMemSibReg(.rsi, .rdx, 1, -1, .r8);
        const b8_chk_bd = try a.label();
        try a.testRegReg(.r8, .r8);
        try a.jcc(.e, b8_chk_bd);
        try a.cmpRegMem(.rdx, .rdi, Tbl.LEN_OR_MASK);
        try a.jcc(.be, b8_chk_bd);
        try a.movMemReg(.rdi, Tbl.LEN_OR_MASK, .rdx);
        try a.bindRawLabel(b8_chk_bd);
        try a.movzxRegMem8(.rax, .rdi, Tbl.FLAGS);
        try a.testRegImm32(.rax, Tbl.FLAG_TRACK_BORDER);
        try a.jcc(.e, ts_ok);
        try a.xorRegReg(.rcx, .rcx);
        try a.testRegReg(.r10, .r10);
        try a.setcc(.ne, .rcx);
        try a.xorRegReg(.rax, .rax);
        try a.testRegReg(.r8, .r8);
        try a.setcc(.ne, .rax);
        try a.subRegReg(.rax, .rcx);
        const b8_call_tb = try a.label();
        try a.testRegReg(.rax, .rax);
        try a.jcc(.ne, b8_call_tb);
        // F2 (`src/table.zig:460-511`): overwriting a non-nil hash key at `key == VM_ASIZE`
        // (or `VM_ASIZE == 0 && key == 1`) still appends into the array and migrates!
        try a.testRegReg(.r8, .r8);
        try a.jcc(.e, ts_ok);
        try a.movRegMem(.rcx, .rdi, Tbl.VM_ASIZE);
        try a.cmpRegReg(.rdx, .rcx);
        try a.jcc(.e, b8_call_tb);
        try a.testRegReg(.rcx, .rcx);
        try a.jcc(.ne, ts_ok);
        try a.cmpRegImm32(.rdx, 1);
        try a.jcc(.ne, ts_ok);
        try a.bindRawLabel(b8_call_tb);
        try a.movRegReg(.rsi, .rdx);
        try a.movRegReg(.rdx, .rax);
        try a.callLabel(bool_track_border);
        try a.jmp(ts_ok);

        // Promote in-place to `.dynamic` and fall through to `ts_dyn`!
        try a.bindRawLabel(ts_promote);
        try a.push(.rdi);
        try a.push(.rdx);
        try a.push(.rcx);
        try a.push(.r8);
        try a.push(.r9);
        try a.callLabel(rtl.tbl_promote_dyn);
        try a.pop(.r9);
        try a.pop(.r8);
        try a.pop(.rcx);
        try a.pop(.rdx);
        try a.pop(.rdi);

        try a.bindRawLabel(ts_dyn);
        // Before growing a large all-positive-int `.dynamic` table (e.g. reverse-fill / presize),
        // demote in-place to `.boxed9` (9 B/elem vs 32 B/slot) if `max_k <= live * 4`!
        const ts_dyn_go = try a.label();
        try a.testRegReg(.r9, .r9);
        try a.jcc(.e, ts_dyn_go);
        try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, ts_dyn_go);
        try a.cmpRegImm32(.rdx, 1);
        try a.jcc(.l, ts_dyn_go);
        try a.movRegImm64(.rax, 0x80000000);
        try a.cmpRegReg(.rdx, .rax);
        try a.jcc(.ae, ts_dyn_go);
        try a.movRegMem(.rax, .rdi, Tbl.CAP);
        try a.cmpRegImm32(.rax, 64);
        try a.jcc(.b, ts_dyn_go);
        try a.movRegMem(.r10, .rdi, Tbl.LEN_OR_MASK);
        try a.movRegReg(.r11, .r10);
        try a.shlRegImm8(.r11, 2); // live * 4
        try a.imulRegRegImm32(.rax, .rax, 3); // cap * 3
        try a.cmpRegReg(.r11, .rax);
        try a.jcc(.b, ts_dyn_go);
        try a.movRegMem32(.rax, .rdi, Tbl.BORDER_SMALL);
        try a.cmpRegReg(.r10, .rax);
        try a.jcc(.ne, ts_dyn_go);
        // Cold path (at grow threshold): scan slots to find max_k and verify density `max_k <= live * 4`.
        try a.push(.rbx);
        try a.push(.r13);
        try a.push(.r14);
        try a.push(.r15);
        try a.push(.rdx); // [rsp+16] = key
        try a.push(.r8); //  [rsp+8]  = val
        try a.push(.r9); //  [rsp+0]  = vtag
        try a.movRegReg(.rbx, .rdi);
        try a.movRegMem(.r13, .rbx, Tbl.CAP); // old_cap
        try a.movRegMem(.r14, .rbx, Tbl.DATA_PTR); // old_slots
        try a.movRegReg(.r15, .rdx); // max_k = new key
        try a.xorRegReg(.rsi, .rsi); // i = 0
        const dd_abort = try a.label();
        const dd_scan = try a.label();
        const dd_scan_nxt = try a.label();
        const dd_scan_dn = try a.label();
        try a.movRegImm64(.r11, 0x80000000);
        try a.bindRawLabel(dd_scan);
        try a.cmpRegReg(.rsi, .r13);
        try a.jcc(.ae, dd_scan_dn);
        try a.movRegReg(.rdi, .rsi);
        try a.shlRegImm8(.rdi, 5);
        try a.addRegReg(.rdi, .r14);
        try a.movzxRegMem8(.rax, .rdi, Tbl.SLOT_KTAG);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, dd_scan_nxt);
        try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, dd_abort);
        try a.movRegMem(.rax, .rdi, Tbl.SLOT_KEY);
        try a.cmpRegImm32(.rax, 1);
        try a.jcc(.l, dd_abort);
        try a.cmpRegReg(.rax, .r11);
        try a.jcc(.ae, dd_abort);
        const dd_le = try a.label();
        try a.cmpRegReg(.rax, .r15);
        try a.jcc(.be, dd_le);
        try a.movRegReg(.r15, .rax);
        try a.bindRawLabel(dd_le);
        try a.bindRawLabel(dd_scan_nxt);
        try a.incReg(.rsi);
        try a.jmp(dd_scan);
        try a.bindRawLabel(dd_scan_dn);
        // Check max_k <= live * 8 (demote before doubling large hash table on presize / reverse fill)
        try a.movRegMem(.rax, .rbx, Tbl.LEN_OR_MASK);
        try a.shlRegImm8(.rax, 3);
        try a.cmpRegReg(.r15, .rax);
        try a.jcc(.a, dd_abort);
        // Allocate `.boxed9` with new_cap = (max_k + 7) & -8 (>= 16)
        try a.push(.r15); // [rsp+0] = max_k
        try a.addRegImm32(.r15, 7);
        try a.andRegImm32(.r15, -8);
        const dd_min_ok = try a.label();
        try a.cmpRegImm32(.r15, 16);
        try a.jcc(.ae, dd_min_ok);
        try a.movRegImm32(.r15, 16);
        try a.bindRawLabel(dd_min_ok);
        try a.movRegReg(.rdi, .r15);
        try a.shlRegImm8(.rdi, 3);
        try a.addRegReg(.rdi, .r15); // new_cap * 9
        try a.callLabel(rtl.buf_alloc); // rax = new_vals, rdx = new_node, rcx = new_bucket_p1
        try a.push(.rax); // [rsp+16] = new_vals
        try a.push(.rdx); // [rsp+8]  = new_node
        try a.push(.rcx); // [rsp+0]  = new_bucket_p1
        // Copy live slots into new_vals (r8) and new_tags (r9 = new_vals + new_cap*8)
        try a.movRegReg(.r8, .rax);
        try a.movRegReg(.r9, .r15);
        try a.shlRegImm8(.r9, 3);
        try a.addRegReg(.r9, .r8);
        try a.xorRegReg(.rsi, .rsi);
        const dd_cp = try a.label();
        const dd_cp_nxt = try a.label();
        const dd_cp_dn = try a.label();
        try a.bindRawLabel(dd_cp);
        try a.cmpRegReg(.rsi, .r13);
        try a.jcc(.ae, dd_cp_dn);
        try a.movRegReg(.rdi, .rsi);
        try a.shlRegImm8(.rdi, 5);
        try a.addRegReg(.rdi, .r14);
        try a.movzxRegMem8(.rax, .rdi, Tbl.SLOT_KTAG);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, dd_cp_nxt);
        try a.movRegMem(.rdx, .rdi, Tbl.SLOT_KEY);
        try a.movRegMem(.rax, .rdi, Tbl.SLOT_VAL);
        try a.storeMemSibReg(.r8, .rdx, 8, -8, .rax);
        try a.movzxRegMem8(.rax, .rdi, Tbl.SLOT_VTAG);
        try a.storeMemSibReg(.r9, .rdx, 1, -1, .rax);
        try a.bindRawLabel(dd_cp_nxt);
        try a.incReg(.rsi);
        try a.jmp(dd_cp);
        try a.bindRawLabel(dd_cp_dn);
        // Free old hash buffer
        try a.movRegMem(.rdi, .rbx, Tbl.DATA_PTR);
        try a.movRegMem(.rsi, .rbx, Tbl.DYN_NODE_PTR);
        try a.movRegMem32(.rdx, .rbx, Tbl.SCHEMA_ID);
        try a.callLabel(rtl.buf_free);
        try a.pop(.rcx); // new_bucket_p1
        try a.pop(.rdx); // new_node
        try a.pop(.rax); // new_vals
        try a.pop(.r10); // max_k
        try a.movRegReg(.r9, .r15);
        try a.shlRegImm8(.r9, 3);
        try a.addRegReg(.r9, .rax); // new_tags
        try a.movByteMemImm(.rbx, Tbl.KIND, @backingInt(layout.TableKind.boxed9));
        try a.movMemReg(.rbx, Tbl.DATA_PTR, .rax);
        try a.movMemReg(.rbx, Tbl.AUX_PTR, .r9);
        try a.movMemReg(.rbx, Tbl.CAP, .r15);
        try a.movMemReg(.rbx, Tbl.LEN_OR_MASK, .r10);
        try a.movMemReg(.rbx, Tbl.DYN_NODE_PTR, .rdx);
        try a.movMemReg32(.rbx, Tbl.SCHEMA_ID, .rcx);
        try a.movMemImm32(.rbx, Tbl.BOOL_SEEN_MASK, 0);
        try a.movzxRegMem8(.rax, .rbx, Tbl.FLAGS);
        try a.andRegImm32(.rax, ~@as(i32, Tbl.FLAG_BORDER_VALID));
        const dd_no_len = try a.label();
        try a.testRegImm32(.rax, Tbl.FLAG_WANTS_LEN);
        try a.jcc(.e, dd_no_len);
        try a.orRegImm32(.rax, Tbl.FLAG_TRACK_BORDER);
        try a.bindRawLabel(dd_no_len);
        try a.movByteMemReg(.rbx, Tbl.FLAGS, .rax);
        try a.pop(.r9);
        try a.pop(.r8);
        try a.pop(.rdx);
        try a.movRegReg(.rdi, .rbx);
        try a.pop(.r15);
        try a.pop(.r14);
        try a.pop(.r13);
        try a.pop(.rbx);
        try a.movRegImm32(.rcx, @backingInt(cfg.ValTag.int));
        try a.jmp(ts_b9);
        try a.bindRawLabel(dd_abort);
        try a.pop(.r9);
        try a.pop(.r8);
        try a.pop(.rdx);
        try a.movRegReg(.rdi, .rbx);
        try a.pop(.r15);
        try a.pop(.r14);
        try a.pop(.r13);
        try a.pop(.rbx);
        try a.movRegImm32(.rcx, @backingInt(cfg.ValTag.int));
        try a.bindRawLabel(ts_dyn_go);
        try a.callLabel(dyn_insert_raw);
        try a.bindRawLabel(ts_ok);
        try a.xorRegReg(.rax, .rax);
        try a.ret();
        try a.bindRawLabel(ts_bad_target);
        try a.movRegImm32(.rax, 1);
        try a.ret();
        try a.bindRawLabel(ts_nil_key);
        try a.movRegImm32(.rax, 2);
        try a.ret();
        try a.bindRawLabel(ts_nan_key);
        try a.movRegImm32(.rax, 3);
        try a.ret();
    }

    // `tbl_len(rdi = val, rsi = tag) -> rax = i64 len, rdx = 0 ok / 1 bad_type`
    if (need_tbl_len) {
        try a.bindRawLabel(rtl.tbl_len);
        const tl_str = try a.label();
        const tl_tbl = try a.label();
        const tl_bad = try a.label();
        try a.cmpRegImm32(.rsi, @backingInt(cfg.ValTag.string));
        try a.jcc(.e, tl_str);
        try a.cmpRegImm32(.rsi, @backingInt(cfg.ValTag.table));
        try a.jcc(.e, tl_tbl);
        try a.jmp(tl_bad);

        try a.bindRawLabel(tl_str);
        // Mahina `#s` counts UTF-8 codepoints: bytes with `(b & 0xC0) != 0x80` (`src/string.zig:180`).
        try a.movRegMem(.rcx, .rdi, StrObj.LEN);
        try a.xorRegReg(.rax, .rax);
        try a.xorRegReg(.r8, .r8);
        const tl_str_lp = try a.label();
        const tl_str_dn = try a.label();
        try a.bindRawLabel(tl_str_lp);
        try a.cmpRegReg(.r8, .rcx);
        try a.jcc(.ae, tl_str_dn);
        try a.loadRegMemSib(.r9, .rdi, .r8, 1, false, StrObj.BYTES);
        try a.andRegImm32(.r9, 0xC0);
        const tl_str_cont = try a.label();
        try a.cmpRegImm32(.r9, 0x80);
        try a.jcc(.e, tl_str_cont);
        try a.incReg(.rax);
        try a.bindRawLabel(tl_str_cont);
        try a.incReg(.r8);
        try a.jmp(tl_str_lp);
        try a.bindRawLabel(tl_str_dn);
        try a.xorRegReg(.rdx, .rdx);
        try a.ret();

        try a.bindRawLabel(tl_tbl);
        try a.movzxRegMem8(.rax, .rdi, Tbl.KIND);
        const tl_dense = try a.label();
        const tl_bool3 = try a.label();
        const tl_rec = try a.label();
        const tl_dyn = try a.label();
        try a.cmpRegImm32(.rax, @backingInt(layout.TableKind.dense_i64));
        try a.jcc(.e, tl_dense);
        try a.cmpRegImm32(.rax, @backingInt(layout.TableKind.dense_f64));
        try a.jcc(.e, tl_dense);
        try a.cmpRegImm32(.rax, @backingInt(layout.TableKind.bool_1bit));
        try a.jcc(.e, tl_dense);
        try a.cmpRegImm32(.rax, @backingInt(layout.TableKind.bool_2bit));
        try a.jcc(.e, tl_bool3);
        try a.cmpRegImm32(.rax, @backingInt(layout.TableKind.bool_1byte));
        try a.jcc(.e, tl_bool3);
        try a.cmpRegImm32(.rax, @backingInt(layout.TableKind.boxed9));
        try a.jcc(.e, tl_bool3);
        try a.cmpRegImm32(.rax, @backingInt(layout.TableKind.record));
        try a.jcc(.e, tl_rec);
        try a.jmp(tl_dyn);

        // B6 `.bool_2bit` / `.bool_1byte` exact `#t` (O(1) contiguous prefix + 64-bit probe-filter cache!)
        try a.bindRawLabel(tl_bool3);
        const tb3_chk_cache = try a.label();
        const tb3_recompute = try a.label();
        // Fast path 1: VM_HASH_COUNT == 0 -> O(1) contiguous prefix check (`src/table.zig:761-766`)
        try a.cmpQwordMemImm8(.rdi, Tbl.VM_HASH_COUNT, 0);
        try a.jcc(.ne, tb3_chk_cache);
        try a.movRegMem(.rsi, .rdi, Tbl.VM_ASIZE);
        try a.cmpRegImm32(.rsi, 1);
        try a.jcc(.be, tl_rec); // returns 0!
        try a.subRegImm32(.rsi, 1); // n = VM_ASIZE - 1
        try a.push(.rsi);
        try a.callLabel(bool_present_i64);
        try a.pop(.rsi);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, tb3_chk_cache);
        try a.movRegReg(.rax, .rsi);
        try a.xorRegReg(.rdx, .rdx);
        try a.ret();

        // Fast path 2: cached border valid (`B6` 64-bit probe filter preserved!)
        try a.bindRawLabel(tb3_chk_cache);
        try a.movzxRegMem8(.rax, .rdi, Tbl.FLAGS);
        try a.testRegImm32(.rax, Tbl.FLAG_BORDER_VALID);
        try a.jcc(.e, tb3_recompute);
        try a.movRegMem(.rax, .rdi, Tbl.BORDER_CACHED);
        try a.xorRegReg(.rdx, .rdx);
        try a.ret();

        // Slow path: exact `src/table.zig:770-811` `lengthSearch` directly over 2-bit/1-byte array,
        // recording probed indices in `r15` (`seen_mask`) for B6 64-bit probe-filter caching.
        try a.bindRawLabel(tb3_recompute);
        try a.push(.rbx);
        try a.push(.r13);
        try a.push(.r14);
        try a.push(.r15);
        try a.movRegReg(.rbx, .rdi); // hdr
        try a.xorRegReg(.r15, .r15); // seen_mask = 0
        try a.movRegMem(.r14, .rbx, Tbl.VM_ASIZE);
        const tb3_unbound = try a.label();
        const tb3_bsearch = try a.label();
        const tb3_store_ret = try a.label();
        try a.cmpRegImm32(.r14, 1);
        try a.jcc(.be, tb3_unbound);
        try a.subRegImm32(.r14, 1); // n = VM_ASIZE - 1
        // Mark n in seen_mask
        try a.movRegImm32(.rax, 1);
        try a.movRegReg(.rcx, .r14);
        try a.shlRegCl(.rax);
        try a.orRegReg(.r15, .rax);
        try a.movRegReg(.rdi, .rbx);
        try a.movRegReg(.rsi, .r14);
        try a.callLabel(bool_present_i64);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.ne, tb3_unbound);
        // Array ends in nil: binary search `[0, n]`
        try a.xorRegReg(.r13, .r13); // lo = 0, hi = r14 (n)
        try a.jmp(tb3_bsearch);

        try a.bindRawLabel(tb3_unbound);
        // r14 = (VM_ASIZE <= 1) ? 0 : VM_ASIZE - 1
        const tb3_n_ok = try a.label();
        try a.cmpQwordMemImm8(.rbx, Tbl.VM_ASIZE, 1);
        try a.jcc(.a, tb3_n_ok);
        try a.xorRegReg(.r14, .r14);
        try a.bindRawLabel(tb3_n_ok);
        const tb3_do_unb = try a.label();
        try a.cmpQwordMemImm8(.rbx, Tbl.VM_HASH_COUNT, 0);
        try a.jcc(.ne, tb3_do_unb);
        try a.movRegReg(.r13, .r14);
        try a.jmp(tb3_store_ret);

        try a.bindRawLabel(tb3_do_unb);
        try a.movRegReg(.r13, .r14); // i = n
        try a.leaRegMem(.r14, .r13, 1); // j = n + 1
        const tb3_unb_lp = try a.label();
        try a.bindRawLabel(tb3_unb_lp);
        try a.movRegImm32(.rax, 1);
        try a.movRegReg(.rcx, .r14);
        try a.shlRegCl(.rax);
        try a.orRegReg(.r15, .rax);
        try a.movRegReg(.rdi, .rbx);
        try a.movRegReg(.rsi, .r14);
        try a.callLabel(bool_present_i64);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, tb3_bsearch);
        try a.movRegReg(.r13, .r14);
        try a.shlRegImm8(.r14, 1);
        try a.jmp(tb3_unb_lp);

        try a.bindRawLabel(tb3_bsearch);
        const tb3_bs_lp = try a.label();
        try a.bindRawLabel(tb3_bs_lp);
        try a.movRegReg(.rax, .r14);
        try a.subRegReg(.rax, .r13);
        try a.cmpRegImm32(.rax, 1);
        try a.jcc(.be, tb3_store_ret);
        try a.movRegReg(.rsi, .r13);
        try a.addRegReg(.rsi, .r14);
        try a.shrRegImm8(.rsi, 1); // mid = (lo + hi) >> 1
        try a.movRegImm32(.rax, 1);
        try a.movRegReg(.rcx, .rsi);
        try a.shlRegCl(.rax);
        try a.orRegReg(.r15, .rax);
        try a.push(.rsi);
        try a.movRegReg(.rdi, .rbx);
        try a.callLabel(bool_present_i64);
        try a.pop(.rsi);
        const tb3_bs_nil = try a.label();
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, tb3_bs_nil);
        try a.movRegReg(.r13, .rsi);
        try a.jmp(tb3_bs_lp);
        try a.bindRawLabel(tb3_bs_nil);
        try a.movRegReg(.r14, .rsi);
        try a.jmp(tb3_bs_lp);

        try a.bindRawLabel(tb3_store_ret);
        try a.movMemReg(.rbx, Tbl.BORDER_CACHED, .r13);
        try a.movMemReg(.rbx, Tbl.BOOL_SEEN_MASK, .r15);
        try a.movzxRegMem8(.rax, .rbx, Tbl.FLAGS);
        try a.orRegImm32(.rax, Tbl.FLAG_BORDER_VALID);
        try a.movByteMemReg(.rbx, Tbl.FLAGS, .rax);
        try a.movRegReg(.rax, .r13);
        try a.xorRegReg(.rdx, .rdx);
        try a.pop(.r15);
        try a.pop(.r14);
        try a.pop(.r13);
        try a.pop(.rbx);
        try a.ret();

        try a.bindRawLabel(tl_dense);
        try a.movRegMem(.rax, .rdi, Tbl.LEN_OR_MASK);
        try a.xorRegReg(.rdx, .rdx);
        try a.ret();

        try a.bindRawLabel(tl_rec);
        try a.xorRegReg(.rax, .rax);
        try a.xorRegReg(.rdx, .rdx);
        try a.ret();

        // G4 `.dynamic` O(1) incremental `BorderInfo` `#t` (exact `src/table.zig` match!)
        try a.bindRawLabel(tl_dyn);
        try a.movzxRegMem8(.rax, .rdi, Tbl.FLAGS);
        const td_recompute = try a.label();
        try a.testRegImm32(.rax, 2); // border_valid?
        try a.jcc(.e, td_recompute);
        try a.movRegMem(.rax, .rdi, Tbl.BORDER_CACHED);
        try a.xorRegReg(.rdx, .rdx);
        try a.ret();

        try a.bindRawLabel(td_recompute);
        try a.push(.rbx);
        try a.push(.r13);
        try a.push(.r14);
        try a.push(.r15);
        try a.movRegReg(.rbx, .rdi); // hdr
        // Exact `src/table.zig:770-811` `lengthSearch` using shadow `VM_ASIZE` & `VM_HASH_COUNT`:
        try a.movRegMem(.r14, .rbx, Tbl.VM_ASIZE);
        const b_unbound = try a.label();
        const b_bsearch = try a.label();
        const b_fast_ret = try a.label();
        try a.cmpRegImm32(.r14, 1);
        try a.jcc(.be, b_unbound);
        try a.movRegReg(.rdi, .rbx);
        try a.leaRegMem(.rsi, .r14, -1);
        try a.callLabel(dyn_find_i64);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.ne, b_unbound);
        try a.xorRegReg(.r13, .r13); // lo = 0
        try a.leaRegMem(.r15, .r14, -1); // hi = asize - 1
        try a.jmp(b_bsearch);

        try a.bindRawLabel(b_unbound);
        try a.xorRegReg(.r13, .r13);
        const b_lo_ok = try a.label();
        try a.cmpRegImm32(.r14, 1);
        try a.jcc(.be, b_lo_ok);
        try a.leaRegMem(.r13, .r14, -1);
        try a.bindRawLabel(b_lo_ok);
        // If VM_HASH_COUNT == 0, return n immediately (src/table.zig:792)
        try a.movRegMem(.rax, .rbx, Tbl.VM_HASH_COUNT);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, b_fast_ret);
        try a.leaRegMem(.r15, .r13, 1); // hi = lo + 1
        const b_dbl = try a.label();
        try a.bindRawLabel(b_dbl);
        try a.movRegReg(.rdi, .rbx);
        try a.movRegReg(.rsi, .r15);
        try a.callLabel(dyn_find_i64);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, b_bsearch);
        try a.movRegReg(.r13, .r15); // lo = hi
        try a.shlRegImm8(.r15, 1); // hi <<= 1
        try a.jmp(b_dbl);

        try a.bindRawLabel(b_bsearch);
        const b_bs_lp = try a.label();
        const b_bs_dn = try a.label();
        try a.bindRawLabel(b_bs_lp);
        try a.movRegReg(.rax, .r15);
        try a.subRegReg(.rax, .r13);
        try a.cmpRegImm32(.rax, 1);
        try a.jcc(.be, b_bs_dn);
        try a.shrRegImm8(.rax, 1);
        try a.addRegReg(.rax, .r13); // mid
        try a.push(.rax);
        try a.movRegReg(.rdi, .rbx);
        try a.movRegReg(.rsi, .rax);
        try a.callLabel(dyn_find_i64);
        try a.pop(.rcx); // mid
        const b_bs_nil = try a.label();
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, b_bs_nil);
        try a.movRegReg(.r13, .rcx);
        try a.jmp(b_bs_lp);
        try a.bindRawLabel(b_bs_nil);
        try a.movRegReg(.r15, .rcx);
        try a.jmp(b_bs_lp);

        try a.bindRawLabel(b_bs_dn);
        try a.bindRawLabel(b_fast_ret);
        try a.movMemReg(.rbx, Tbl.BORDER_CACHED, .r13);
        try a.movzxRegMem8(.rax, .rbx, Tbl.FLAGS);
        try a.orRegImm32(.rax, 2);
        try a.movByteMemReg(.rbx, Tbl.FLAGS, .rax);
        try a.movRegReg(.rax, .r13);
        try a.xorRegReg(.rdx, .rdx);
        try a.pop(.r15);
        try a.pop(.r14);
        try a.pop(.r13);
        try a.pop(.rbx);
        try a.ret();

        try a.bindRawLabel(tl_bad);
        try a.movRegImm32(.rdx, 1);
        try a.ret();
    }

    // B6 internal helper: `bool_present_i64(rdi = TableHdr*, rsi = key_1based) -> rax = 0|1`
    // Preserves rbx, r13, r14, r15, rdi, rsi.
    if (need_tbl_set or need_tbl_len) {
        try a.bindRawLabel(bool_present_i64);
        const bp_zero = try a.label();
        const bp_b8 = try a.label();
        const bp_b9 = try a.label();
        try a.cmpRegImm32(.rsi, 1);
        try a.jcc(.l, bp_zero);
        try a.cmpRegMem(.rsi, .rdi, Tbl.CAP);
        try a.jcc(.g, bp_zero);
        try a.cmpByteMemImm(.rdi, Tbl.KIND, @backingInt(layout.TableKind.boxed9));
        try a.jcc(.e, bp_b9);
        try a.movRegMem(.r8, .rdi, Tbl.DATA_PTR);
        try a.testRegReg(.r8, .r8);
        try a.jcc(.e, bp_zero);
        try a.cmpByteMemImm(.rdi, Tbl.KIND, @backingInt(layout.TableKind.bool_1byte));
        try a.jcc(.e, bp_b8);
        // bool_2bit: ((w[(k-1)>>5] >> (((k-1)&31)<<1)) & 3) != 0
        try a.leaRegMem(.rdx, .rsi, -1);
        try a.movRegReg(.rcx, .rdx);
        try a.shrRegImm8(.rdx, 5);
        try a.loadRegMemSib(.rax, .r8, .rdx, 8, false, 0);
        try a.andRegImm32(.rcx, 31);
        try a.shlRegImm8(.rcx, 1);
        try a.shrRegCl(.rax);
        try a.andRegImm32(.rax, 3);
        try a.testRegReg(.rax, .rax);
        try a.setcc(.ne, .rax);
        try a.ret();

        try a.bindRawLabel(bp_b9);
        try a.movRegMem(.r8, .rdi, Tbl.AUX_PTR);
        try a.testRegReg(.r8, .r8);
        try a.jcc(.e, bp_zero);
        try a.bindRawLabel(bp_b8);
        try a.loadRegMemSib(.rax, .r8, .rsi, 1, false, -1);
        try a.testRegReg(.rax, .rax);
        try a.setcc(.ne, .rax);
        try a.ret();

        try a.bindRawLabel(bp_zero);
        try a.xorRegReg(.rax, .rax);
        try a.ret();
    }

    // B6 internal helper: `bool_recount_bins(rdi = TableHdr*)`
    // Rebuilds `BORDER_BINS[0..31]` & `BORDER_SMALL` from `1..min(LEN_OR_MASK, CAP)` when `FLAG_BINS_DIRTY`.
    if (need_tbl_set) {
        try a.bindRawLabel(bool_recount_bins);
        try a.push(.rbx);
        try a.push(.r13);
        try a.push(.r14);
        try a.movRegReg(.rbx, .rdi);
        // Clear FLAG_BINS_DIRTY
        try a.movzxRegMem8(.rax, .rbx, Tbl.FLAGS);
        try a.andRegImm32(.rax, ~@as(i32, Tbl.FLAG_BINS_DIRTY));
        try a.movByteMemReg(.rbx, Tbl.FLAGS, .rax);
        // Zero BORDER_SMALL and BORDER_BINS[0..31]
        try a.movDwordMemImm(.rbx, Tbl.BORDER_SMALL, 0);
        try a.leaRegMem(.rdi, .rbx, Tbl.BORDER_BINS);
        try a.xorRegReg(.rax, .rax);
        try a.movRegImm32(.rcx, 16);
        try a.repStosq();
        // r14 = min(LEN_OR_MASK, CAP)
        try a.movRegMem(.r14, .rbx, Tbl.LEN_OR_MASK);
        const br_cap_ok = try a.label();
        try a.cmpRegMem(.r14, .rbx, Tbl.CAP);
        try a.jcc(.be, br_cap_ok);
        try a.movRegMem(.r14, .rbx, Tbl.CAP);
        try a.bindRawLabel(br_cap_ok);
        try a.movRegImm32(.r13, 1); // k = 1
        const br_lp = try a.label();
        const br_nxt = try a.label();
        const br_dn = try a.label();
        try a.bindRawLabel(br_lp);
        try a.cmpRegReg(.r13, .r14);
        try a.jcc(.g, br_dn);
        try a.movRegReg(.rdi, .rbx);
        try a.movRegReg(.rsi, .r13);
        try a.callLabel(bool_present_i64);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, br_nxt);
        try a.bsrRegReg32(.rcx, .r13);
        try a.incReg(.rcx);
        try a.loadRegMemSib(.rax, .rbx, .rcx, 4, false, Tbl.BORDER_BINS);
        try a.incReg(.rax);
        try a.storeMemSibReg(.rbx, .rcx, 4, Tbl.BORDER_BINS, .rax);
        try a.movRegMem32(.rax, .rbx, Tbl.BORDER_SMALL);
        try a.incReg(.rax);
        try a.movMemReg32(.rbx, Tbl.BORDER_SMALL, .rax);
        try a.bindRawLabel(br_nxt);
        try a.incReg(.r13);
        try a.jmp(br_lp);
        try a.bindRawLabel(br_dn);
        try a.pop(.r14);
        try a.pop(.r13);
        try a.pop(.rbx);
        try a.ret();

        // B6 internal helper: `bool_track_border(rdi = TableHdr*, rsi = key_1based, rdx = delta (+1|-1))`
        // Exact `src/table.zig` VM_ASIZE/VM_HASH_COUNT + B6 incremental bins + 64-bit probe-filter cache.
        try a.bindRawLabel(bool_track_border);
        try a.push(.rbx);
        try a.push(.r13);
        try a.push(.r14);
        try a.push(.r15);
        try a.movRegReg(.rbx, .rdi); // hdr
        try a.movRegReg(.r13, .rsi); // key >= 1
        try a.movRegReg(.r14, .rdx); // delta (+1 or -1)

        // F2: delta == 0 means overwriting an existing hash-resident key at `key == VM_ASIZE`
        // (or `VM_ASIZE == 0 && key == 1`): bins already count it; promote from hash & migrate!
        const btb_ov_promote = try a.label();
        try a.testRegReg(.r14, .r14);
        try a.jcc(.e, btb_ov_promote);

        // 1. Update BORDER_BINS[bsr32(key)+1] += delta and BORDER_SMALL += delta (for key < 2^31)
        const btb_bins_done = try a.label();
        try a.movRegImm64(.rax, 0x80000000);
        try a.cmpRegReg(.r13, .rax);
        try a.jcc(.ae, btb_bins_done);
        try a.bsrRegReg32(.rcx, .r13);
        try a.incReg(.rcx);
        try a.loadRegMemSib(.rax, .rbx, .rcx, 4, false, Tbl.BORDER_BINS);
        try a.addRegReg(.rax, .r14);
        try a.storeMemSibReg(.rbx, .rcx, 4, Tbl.BORDER_BINS, .rax);
        try a.movRegMem32(.rax, .rbx, Tbl.BORDER_SMALL);
        try a.addRegReg(.rax, .r14);
        try a.movMemReg32(.rbx, Tbl.BORDER_SMALL, .rax);
        try a.bindRawLabel(btb_bins_done);

        // 2. B6 64-bit probe-filter check: invalidate FLAG_BORDER_VALID if `(BOOL_SEEN_MASK >> (key&63)) & 1 != 0`
        //    or `key >= VM_ASIZE - 1` (or VM_ASIZE <= 1).
        const btb_inval_chk = try a.label();
        const btb_keep_cache = try a.label();
        try a.movRegMem(.rax, .rbx, Tbl.VM_ASIZE);
        try a.cmpRegImm32(.rax, 1);
        try a.jcc(.be, btb_inval_chk);
        try a.subRegImm32(.rax, 1); // VM_ASIZE - 1
        try a.cmpRegReg(.r13, .rax);
        try a.jcc(.ae, btb_inval_chk);
        try a.movRegReg(.rcx, .r13);
        try a.andRegImm32(.rcx, 63);
        try a.btMemReg(.rbx, Tbl.BOOL_SEEN_MASK, .rcx);
        try a.jcc(.ae, btb_keep_cache); // CF == 0 -> untouched by previous border search!
        try a.bindRawLabel(btb_inval_chk);
        try a.movzxRegMem8(.rax, .rbx, Tbl.FLAGS);
        try a.andRegImm32(.rax, ~@as(i32, Tbl.FLAG_BORDER_VALID));
        try a.movByteMemReg(.rbx, Tbl.FLAGS, .rax);
        try a.bindRawLabel(btb_keep_cache);

        // 3. Exact `src/table.zig` VM_ASIZE / VM_HASH_COUNT / VM_REHASH_THRESH update
        const btb_ins = try a.label();
        const btb_done = try a.label();
        const btb_migrate = try a.label();
        try a.cmpRegImm32(.r14, 0);
        try a.jcc(.g, btb_ins);
        // Delete (delta == -1): if key >= VM_ASIZE, decrement VM_HASH_COUNT and invalidate cache
        try a.cmpRegMem(.r13, .rbx, Tbl.VM_ASIZE);
        try a.jcc(.b, btb_done);
        try a.decMemQword(.rbx, Tbl.VM_HASH_COUNT);
        try a.movzxRegMem8(.rax, .rbx, Tbl.FLAGS);
        try a.andRegImm32(.rax, ~@as(i32, Tbl.FLAG_BORDER_VALID));
        try a.movByteMemReg(.rbx, Tbl.FLAGS, .rax);
        try a.jmp(btb_done);

        // Insert (delta == +1)
        try a.bindRawLabel(btb_ins);
        try a.movRegMem(.rax, .rbx, Tbl.VM_ASIZE);
        try a.cmpRegReg(.r13, .rax);
        try a.jcc(.b, btb_done); // Case 1: key < VM_ASIZE (already array-resident!)

        // Key >= VM_ASIZE: invalidate border cache
        try a.movzxRegMem8(.rdx, .rbx, Tbl.FLAGS);
        try a.andRegImm32(.rdx, ~@as(i32, Tbl.FLAG_BORDER_VALID));
        try a.movByteMemReg(.rbx, Tbl.FLAGS, .rdx);

        // Case 2: key == VM_ASIZE (contiguous append)
        const btb_c3 = try a.label();
        try a.cmpRegReg(.r13, .rax);
        try a.jcc(.ne, btb_c3);
        try a.incReg(.rax);
        try a.movMemReg(.rbx, Tbl.VM_ASIZE, .rax);
        try a.jmp(btb_migrate);

        // Case 3: VM_ASIZE == 0 and key == 1 -> VM_ASIZE = 2 + migrate
        try a.bindRawLabel(btb_c3);
        const btb_c4 = try a.label();
        try a.testRegReg(.rax, .rax);
        try a.jcc(.ne, btb_c4);
        try a.cmpRegImm32(.r13, 1);
        try a.jcc(.ne, btb_c4);
        try a.movMemImm32(.rbx, Tbl.VM_ASIZE, 2);
        try a.jmp(btb_migrate);

        // Case 4: key > VM_ASIZE (hash insert / rehash trigger: `(hash_count + 1) >= thresh`)
        try a.bindRawLabel(btb_c4);
        try a.movRegMem(.r8, .rbx, Tbl.VM_HASH_COUNT);
        try a.movRegMem(.rax, .rbx, Tbl.VM_REHASH_THRESH);
        const btb_th_ok = try a.label();
        try a.testRegReg(.rax, .rax);
        try a.jcc(.ne, btb_th_ok);
        try a.movRegImm32(.rax, 4);
        try a.bindRawLabel(btb_th_ok);
        const btb_rehash = try a.label();
        try a.leaRegMem(.rcx, .r8, 1); // hash_count + 1
        try a.cmpRegReg(.rcx, .rax);
        try a.jcc(.ae, btb_rehash); // (hash_count + 1) >= thresh -> rehash!
        try a.incMemQword(.rbx, Tbl.VM_HASH_COUNT);
        try a.jmp(btb_done);

        // Rehash: refresh bins if FLAG_BINS_DIRTY, then run `computeArraySize` over BORDER_BINS[0..31]
        try a.bindRawLabel(btb_rehash);
        const btb_bins_clean = try a.label();
        try a.movzxRegMem8(.rax, .rbx, Tbl.FLAGS);
        try a.testRegImm32(.rax, Tbl.FLAG_BINS_DIRTY);
        try a.jcc(.e, btb_bins_clean);
        try a.movRegReg(.rdi, .rbx);
        try a.callLabel(bool_recount_bins);
        try a.bindRawLabel(btb_bins_clean);

        // na_total * 3 in r8
        try a.movRegMem32(.r8, .rbx, Tbl.BORDER_SMALL);
        try a.movRegReg(.rax, .r8);
        try a.shlRegImm8(.r8, 1);
        try a.addRegReg(.r8, .rax); // na_total * 3
        try a.xorRegReg(.r14, .r14); // opt = 0
        try a.xorRegReg(.r15, .r15); // a_seen = 0
        try a.xorRegReg(.rsi, .rsi); // opt_count = 0
        try a.xorRegReg(.rcx, .rcx); // i = 0
        try a.movRegImm32(.r9, 1); // twotoi = 1
        const btb_rh_lp = try a.label();
        const btb_rh_dn = try a.label();
        try a.bindRawLabel(btb_rh_lp);
        try a.cmpRegImm32(.rcx, 31);
        try a.jcc(.a, btb_rh_dn);
        try a.cmpRegReg(.r9, .r8);
        try a.jcc(.a, btb_rh_dn);
        try a.loadRegMemSib(.rax, .rbx, .rcx, 4, false, Tbl.BORDER_BINS);
        try a.addRegReg(.r15, .rax);
        const btb_rh_sk = try a.label();
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, btb_rh_sk);
        try a.movRegReg(.rdx, .r15);
        try a.shlRegImm8(.rdx, 1);
        try a.addRegReg(.rdx, .r15); // a_seen * 3
        try a.cmpRegReg(.r9, .rdx);
        try a.jcc(.a, btb_rh_sk);
        try a.movRegReg(.r14, .r9);
        try a.movRegReg(.rsi, .r15); // opt_count
        try a.bindRawLabel(btb_rh_sk);
        try a.incReg(.rcx);
        try a.shlRegImm8(.r9, 1);
        try a.jmp(btb_rh_lp);

        try a.bindRawLabel(btb_rh_dn);
        const btb_rh_grew = try a.label();
        try a.cmpRegMem(.r14, .rbx, Tbl.VM_ASIZE);
        try a.jcc(.a, btb_rh_grew);
        // Did not grow: thresh = max(hash_count * 2, 4); hash_count += 1
        try a.movRegMem(.rax, .rbx, Tbl.VM_HASH_COUNT);
        try a.shlRegImm8(.rax, 1);
        const btb_ng_ok = try a.label();
        try a.cmpRegImm32(.rax, 4);
        try a.jcc(.ae, btb_ng_ok);
        try a.movRegImm32(.rax, 4);
        try a.bindRawLabel(btb_ng_ok);
        try a.movMemReg(.rbx, Tbl.VM_REHASH_THRESH, .rax);
        try a.incMemQword(.rbx, Tbl.VM_HASH_COUNT);
        try a.jmp(btb_done);

        try a.bindRawLabel(btb_rh_grew);
        try a.movMemReg(.rbx, Tbl.VM_ASIZE, .r14);
        const btb_not_in = try a.label();
        try a.cmpRegReg(.r13, .r14);
        try a.jcc(.ae, btb_not_in);
        // Subcase 4a: key < opt -> hash_count = BORDER_SMALL - opt_count
        try a.movRegMem32(.rax, .rbx, Tbl.BORDER_SMALL);
        try a.subRegReg(.rax, .rsi);
        try a.movMemReg(.rbx, Tbl.VM_HASH_COUNT, .rax);
        try a.shlRegImm8(.rax, 1);
        const btb_4a_ok = try a.label();
        try a.cmpRegImm32(.rax, 4);
        try a.jcc(.ae, btb_4a_ok);
        try a.movRegImm32(.rax, 4);
        try a.bindRawLabel(btb_4a_ok);
        try a.movMemReg(.rbx, Tbl.VM_REHASH_THRESH, .rax);
        try a.jmp(btb_done);

        try a.bindRawLabel(btb_not_in);
        // hash_before = BORDER_SMALL - 1 - opt_count; thresh = max(hash_before * 2, 4)
        try a.movRegMem32(.r8, .rbx, Tbl.BORDER_SMALL);
        try a.subRegImm32(.r8, 1);
        try a.subRegReg(.r8, .rsi);
        try a.movRegReg(.rax, .r8);
        try a.shlRegImm8(.rax, 1);
        const btb_4bc_ok = try a.label();
        try a.cmpRegImm32(.rax, 4);
        try a.jcc(.ae, btb_4bc_ok);
        try a.movRegImm32(.rax, 4);
        try a.bindRawLabel(btb_4bc_ok);
        try a.movMemReg(.rbx, Tbl.VM_REHASH_THRESH, .rax);
        const btb_4c = try a.label();
        try a.cmpRegReg(.r13, .r14);
        try a.jcc(.ne, btb_4c);
        try a.movMemReg(.rbx, Tbl.VM_HASH_COUNT, .r8);
        try a.incReg(.r14);
        try a.movMemReg(.rbx, Tbl.VM_ASIZE, .r14);
        try a.jmp(btb_migrate);
        try a.bindRawLabel(btb_4c);
        try a.incReg(.r8);
        try a.movMemReg(.rbx, Tbl.VM_HASH_COUNT, .r8);
        try a.jmp(btb_done);

        // F2 overwrite-at-VM_ASIZE handler (delta == 0, key was already hash-resident)
        try a.bindRawLabel(btb_ov_promote);
        try a.movzxRegMem8(.rax, .rbx, Tbl.FLAGS);
        try a.andRegImm32(.rax, ~@as(i32, Tbl.FLAG_BORDER_VALID));
        try a.movByteMemReg(.rbx, Tbl.FLAGS, .rax);
        try a.decMemQword(.rbx, Tbl.VM_HASH_COUNT);
        try a.movRegMem(.rax, .rbx, Tbl.VM_ASIZE);
        const btb_ov_seed1 = try a.label();
        try a.cmpRegReg(.r13, .rax);
        try a.jcc(.ne, btb_ov_seed1);
        try a.incReg(.rax);
        try a.movMemReg(.rbx, Tbl.VM_ASIZE, .rax);
        try a.jmp(btb_migrate);
        try a.bindRawLabel(btb_ov_seed1);
        try a.movMemImm32(.rbx, Tbl.VM_ASIZE, 2);

        // Migrate contiguous keys already present at VM_ASIZE from hash into array
        try a.bindRawLabel(btb_migrate);
        try a.movRegReg(.rdi, .rbx);
        try a.movRegMem(.rsi, .rbx, Tbl.VM_ASIZE);
        try a.callLabel(bool_present_i64);
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, btb_done);
        try a.decMemQword(.rbx, Tbl.VM_HASH_COUNT);
        try a.incMemQword(.rbx, Tbl.VM_ASIZE);
        try a.jmp(btb_migrate);

        try a.bindRawLabel(btb_done);
        try a.pop(.r15);
        try a.pop(.r14);
        try a.pop(.r13);
        try a.pop(.rbx);
        try a.ret();
    }

    // `dense_reserve(rdi = TableHdr*, rsi = target_cap, rdx = mode (0=1B,1=2bit,2=1bit,3=8B), rcx = expected_kind)`
    // Exact page-rounded (or stack-arena slab-bucketed <= 32 KiB) pre-reservation for dense arrays.
    // All allocated buffers are >= 64 B and multiples of 64 B (32-byte YMM safe!).
    // Preserves rbx, rbp, r12-r15; never modifies `Tbl.LEN_OR_MASK`.
    if (need_dense_reserve) {
        try a.bindRawLabel(rtl.dense_reserve);
        const dr_done = try a.label();
        const dr_pop = try a.label();
        const dr_big = try a.label();
        const dr_sm_nc = try a.label();
        const dr_bg_mmap = try a.label();
        const dr_bg_nc = try a.label();
        try a.movzxRegMem8(.rax, .rdi, Tbl.KIND);
        try a.cmpRegReg(.rax, .rcx);
        try a.jcc(.ne, dr_done);
        try a.cmpRegMem(.rsi, .rdi, Tbl.CAP);
        try a.jcc(.be, dr_done);
        try a.push(.rbx);
        try a.push(.r13);
        try a.push(.r14);
        try a.push(.r15);
        try a.movRegReg(.rbx, .rdi); // TableHdr*
        try a.movRegReg(.r13, .rsi); // target_cap
        try a.movRegReg(.r14, .rdx); // mode: 0=1B, 1=2bit, 2=1bit, 3=8B

        // Mode 4 = `.boxed9` (vals[new_cap]*8 + tags[new_cap]*1 in one contiguous allocation)
        const dr_b9 = try a.label();
        try a.cmpRegImm32(.r14, 4);
        try a.jcc(.e, dr_b9);

        // Compute r15 = min_bytes from (r13, r14)
        const dr_m1 = try a.label();
        const dr_m2 = try a.label();
        const dr_m3 = try a.label();
        const dr_bytes_ok = try a.label();
        try a.movRegReg(.r15, .r13);
        try a.cmpRegImm32(.r14, 0);
        try a.jcc(.e, dr_bytes_ok);
        try a.cmpRegImm32(.r14, 1);
        try a.jcc(.e, dr_m1);
        try a.cmpRegImm32(.r14, 2);
        try a.jcc(.e, dr_m2);
        try a.jmp(dr_m3);
        try a.bindRawLabel(dr_m1); // 2-bit: (cap + 3) >> 2
        try a.addRegImm32(.r15, 3);
        try a.shrRegImm8(.r15, 2);
        try a.jmp(dr_bytes_ok);
        try a.bindRawLabel(dr_m2); // 1-bit: (cap + 7) >> 3
        try a.addRegImm32(.r15, 7);
        try a.shrRegImm8(.r15, 3);
        try a.jmp(dr_bytes_ok);
        try a.bindRawLabel(dr_m3); // 8-byte: cap << 3
        try a.shlRegImm8(.r15, 3);
        try a.bindRawLabel(dr_bytes_ok);

        try a.cmpRegImm32(.r15, 32768);
        try a.jcc(.a, dr_big);

        // Small path (<= 32 KiB): buf_alloc (B7 stack-first arena / BUF_FREE, 0 syscalls!)
        try a.movRegReg(.rdi, .r15);
        try a.callLabel(rtl.buf_alloc); // rax = new_ptr, rdx = new_node, rcx = bucket_p1
        try a.push(.rax); // [rsp+16] = new_ptr
        try a.push(.rdx); // [rsp+8]  = new_node
        try a.push(.rcx); // [rsp+0]  = bucket_p1
        try a.movRegMem(.rsi, .rbx, Tbl.DATA_PTR);
        try a.testRegReg(.rsi, .rsi);
        try a.jcc(.e, dr_sm_nc);
        try emitDenseCopyBytes(a, .rbx, .r14, .rcx);
        try a.testRegReg(.rcx, .rcx);
        try a.jcc(.e, dr_sm_nc);
        try a.movRegMem(.rdi, .rsp, 16);
        try a.repMovsb();
        try a.bindRawLabel(dr_sm_nc);
        try a.movRegMem(.rdi, .rbx, Tbl.DATA_PTR);
        try a.movRegMem(.rsi, .rbx, Tbl.DYN_NODE_PTR);
        try a.movRegMem32(.rdx, .rbx, Tbl.SCHEMA_ID);
        try a.callLabel(rtl.buf_free);
        try a.pop(.r9); // bucket_p1
        try a.pop(.rdx); // new_node
        try a.pop(.rax); // new_ptr
        // alloc_bytes = 64 << (bucket_p1 - 1)
        try a.movRegImm32(.r8, 64);
        try a.movRegReg(.rcx, .r9);
        try a.subRegImm32(.rcx, 1);
        try a.shlRegCl(.r8);
        try emitBytesToCap(a, .r8, .r14);
        try a.movMemReg(.rbx, Tbl.DATA_PTR, .rax);
        try a.movMemReg(.rbx, Tbl.DYN_NODE_PTR, .rdx);
        try a.movMemReg32(.rbx, Tbl.SCHEMA_ID, .r9);
        try a.movMemReg(.rbx, Tbl.CAP, .r8);
        try a.jmp(dr_pop);

        // Big path (> 32 KiB): exact page-rounded dyn_mremap / dyn_mmap (zero 2x over-allocation!)
        try a.bindRawLabel(dr_big);
        try a.addRegImm32(.r15, 4095);
        try a.andRegImm32(.r15, -4096);
        try a.movRegMem(.rdi, .rbx, Tbl.DYN_NODE_PTR);
        try a.testRegReg(.rdi, .rdi);
        try a.jcc(.e, dr_bg_mmap);
        try a.movRegReg(.rsi, .r15);
        try a.callLabel(rtl.dyn_mremap); // rax = new_ptr
        try a.movMemReg(.rbx, Tbl.DATA_PTR, .rax);
        try a.movRegReg(.r8, .r15);
        try emitBytesToCap(a, .r8, .r14);
        try a.movMemReg(.rbx, Tbl.CAP, .r8);
        try a.jmp(dr_pop);

        try a.bindRawLabel(dr_bg_mmap);
        try a.movRegReg(.rdi, .r15);
        try a.callLabel(rtl.dyn_mmap); // rax = new_ptr, rdx = new_node
        try a.push(.rax); // [rsp+8] = new_ptr
        try a.push(.rdx); // [rsp+0] = new_node
        try a.movRegMem(.rsi, .rbx, Tbl.DATA_PTR);
        try a.testRegReg(.rsi, .rsi);
        try a.jcc(.e, dr_bg_nc);
        try emitDenseCopyBytes(a, .rbx, .r14, .rcx);
        try a.testRegReg(.rcx, .rcx);
        try a.jcc(.e, dr_bg_nc);
        try a.movRegMem(.rdi, .rsp, 8);
        try a.repMovsb();
        try a.bindRawLabel(dr_bg_nc);
        try a.movRegMem(.rdi, .rbx, Tbl.DATA_PTR);
        try a.xorRegReg(.rsi, .rsi);
        try a.movRegMem32(.rdx, .rbx, Tbl.SCHEMA_ID);
        try a.callLabel(rtl.buf_free);
        try a.pop(.rdx); // new_node
        try a.pop(.rax); // new_ptr
        try a.movMemReg(.rbx, Tbl.DATA_PTR, .rax);
        try a.movMemReg(.rbx, Tbl.DYN_NODE_PTR, .rdx);
        try a.movDwordMemImm(.rbx, Tbl.SCHEMA_ID, 0);
        try a.movRegReg(.r8, .r15);
        try emitBytesToCap(a, .r8, .r14);
        try a.movMemReg(.rbx, Tbl.CAP, .r8);
        try a.jmp(dr_pop);

        // `.boxed9` reserve: align new_cap to multiple of 8 >= 16 so vals_ptr and tags_ptr are 64B-aligned
        try a.bindRawLabel(dr_b9);
        try a.addRegImm32(.r13, 7);
        try a.andRegImm32(.r13, -8);
        const dr_b9_min_ok = try a.label();
        try a.cmpRegImm32(.r13, 16);
        try a.jcc(.ae, dr_b9_min_ok);
        try a.movRegImm32(.r13, 16);
        try a.bindRawLabel(dr_b9_min_ok);
        const dr_b9_sz_ok = try a.label();
        try a.movRegImm64(.rcx, @as(i64, 1) << 37);
        try a.cmpRegReg(.r13, .rcx);
        try a.jcc(.b, dr_b9_sz_ok);
        try a.movRegImm64(.rdi, @as(i64, 1) << 41);
        try a.callLabel(rtl.dyn_mmap);
        try a.bindRawLabel(dr_b9_sz_ok);
        try a.movRegReg(.r15, .r13);
        try a.shlRegImm8(.r15, 3);
        try a.addRegReg(.r15, .r13); // min_bytes = new_cap * 9
        const dr_b9_big = try a.label();
        try a.cmpRegImm32(.r15, 32768);
        try a.jcc(.a, dr_b9_big);

        // Small `.boxed9` (<= 32 KiB): buf_alloc (zeroed, 0 syscalls!)
        try a.movRegReg(.rdi, .r15);
        try a.callLabel(rtl.buf_alloc); // rax=new_ptr, rdx=new_node, rcx=bucket_p1
        try a.push(.rax); // [rsp+16]
        try a.push(.rdx); // [rsp+8]
        try a.push(.rcx); // [rsp+0]
        const dr_b9_sm_nc = try a.label();
        try a.movRegMem(.rsi, .rbx, Tbl.DATA_PTR);
        try a.testRegReg(.rsi, .rsi);
        try a.jcc(.e, dr_b9_sm_nc);
        try a.movRegMem(.rcx, .rbx, Tbl.CAP);
        try a.testRegReg(.rcx, .rcx);
        try a.jcc(.e, dr_b9_sm_nc);
        try a.movRegMem(.rdi, .rsp, 16);
        try a.repMovsq(); // copy old_cap vals
        try a.movRegMem(.rsi, .rbx, Tbl.AUX_PTR);
        try a.movRegMem(.rcx, .rbx, Tbl.CAP);
        try a.movRegReg(.rdi, .r13);
        try a.shlRegImm8(.rdi, 3);
        try a.addRegMem(.rdi, .rsp, 16);
        try a.repMovsb(); // copy old_cap tags
        try a.bindRawLabel(dr_b9_sm_nc);
        try a.movRegMem(.rdi, .rbx, Tbl.DATA_PTR);
        try a.movRegMem(.rsi, .rbx, Tbl.DYN_NODE_PTR);
        try a.movRegMem32(.rdx, .rbx, Tbl.SCHEMA_ID);
        try a.callLabel(rtl.buf_free);
        try a.pop(.r9);
        try a.pop(.rdx);
        try a.pop(.rax);
        try a.movRegReg(.r8, .r13);
        try a.shlRegImm8(.r8, 3);
        try a.addRegReg(.r8, .rax);
        try a.movMemReg(.rbx, Tbl.DATA_PTR, .rax);
        try a.movMemReg(.rbx, Tbl.AUX_PTR, .r8);
        try a.movMemReg(.rbx, Tbl.DYN_NODE_PTR, .rdx);
        try a.movMemReg32(.rbx, Tbl.SCHEMA_ID, .r9);
        try a.movMemReg(.rbx, Tbl.CAP, .r13);
        try a.jmp(dr_pop);

        // Big `.boxed9` (> 32 KiB): page-rounded mremap (when doubling) or mmap
        try a.bindRawLabel(dr_b9_big);
        try a.addRegImm32(.r15, 4095);
        try a.andRegImm32(.r15, -4096);
        const dr_b9_bg_mmap = try a.label();
        try a.movRegMem(.rdi, .rbx, Tbl.DYN_NODE_PTR);
        try a.testRegReg(.rdi, .rdi);
        try a.jcc(.e, dr_b9_bg_mmap);
        try a.movRegMem(.r14, .rbx, Tbl.CAP);
        try a.movRegReg(.rax, .r14);
        try a.shlRegImm8(.rax, 1);
        try a.cmpRegReg(.r13, .rax);
        try a.jcc(.b, dr_b9_bg_mmap);
        try a.movRegReg(.rsi, .r15);
        try a.callLabel(rtl.dyn_mremap); // rax = new_ptr
        try a.movRegReg(.rsi, .r14);
        try a.shlRegImm8(.rsi, 3);
        try a.addRegReg(.rsi, .rax);
        try a.movRegReg(.rdi, .r13);
        try a.shlRegImm8(.rdi, 3);
        try a.addRegReg(.rdi, .rax);
        try a.movRegReg(.r8, .rdi);
        try a.movRegReg(.rcx, .r14);
        try a.repMovsb();
        try a.movMemReg(.rbx, Tbl.DATA_PTR, .rax);
        try a.movMemReg(.rbx, Tbl.AUX_PTR, .r8);
        try a.movMemReg(.rbx, Tbl.CAP, .r13);
        try a.jmp(dr_pop);

        try a.bindRawLabel(dr_b9_bg_mmap);
        try a.movRegReg(.rdi, .r15);
        try a.callLabel(rtl.dyn_mmap); // rax=new_ptr, rdx=new_node
        try a.push(.rax); // [rsp+8]
        try a.push(.rdx); // [rsp+0]
        const dr_b9_bg_nc = try a.label();
        try a.movRegMem(.rsi, .rbx, Tbl.DATA_PTR);
        try a.testRegReg(.rsi, .rsi);
        try a.jcc(.e, dr_b9_bg_nc);
        try a.movRegMem(.rcx, .rbx, Tbl.CAP);
        try a.testRegReg(.rcx, .rcx);
        try a.jcc(.e, dr_b9_bg_nc);
        try a.movRegMem(.rdi, .rsp, 8);
        try a.repMovsq();
        try a.movRegMem(.rsi, .rbx, Tbl.AUX_PTR);
        try a.movRegMem(.rcx, .rbx, Tbl.CAP);
        try a.movRegReg(.rdi, .r13);
        try a.shlRegImm8(.rdi, 3);
        try a.addRegMem(.rdi, .rsp, 8);
        try a.repMovsb();
        try a.bindRawLabel(dr_b9_bg_nc);
        try a.movRegMem(.rdi, .rbx, Tbl.DATA_PTR);
        try a.movRegMem(.rsi, .rbx, Tbl.DYN_NODE_PTR);
        try a.movRegMem32(.rdx, .rbx, Tbl.SCHEMA_ID);
        try a.callLabel(rtl.buf_free);
        try a.pop(.rdx);
        try a.pop(.rax);
        try a.movRegReg(.r8, .r13);
        try a.shlRegImm8(.r8, 3);
        try a.addRegReg(.r8, .rax);
        try a.movMemReg(.rbx, Tbl.DATA_PTR, .rax);
        try a.movMemReg(.rbx, Tbl.AUX_PTR, .r8);
        try a.movMemReg(.rbx, Tbl.DYN_NODE_PTR, .rdx);
        try a.movDwordMemImm(.rbx, Tbl.SCHEMA_ID, 0);
        try a.movMemReg(.rbx, Tbl.CAP, .r13);

        try a.bindRawLabel(dr_pop);
        try a.pop(.r15);
        try a.pop(.r14);
        try a.pop(.r13);
        try a.pop(.rbx);
        try a.bindRawLabel(dr_done);
        try a.ret();
    }

    // B7 helper: `bool_zero_avx2(rdi = ptr, rsi = bytes)` — rounds up to 32B (all buffers are >=64B-multiple)
    if (need_bool_zero_avx2) {
        try a.bindRawLabel(rtl.bool_zero_avx2);
        const bz_done = try a.label();
        try a.testRegReg(.rsi, .rsi);
        try a.jcc(.e, bz_done);
        try a.addRegImm32(.rsi, 31);
        try a.andRegImm32(.rsi, -32);
        try avx2.vpxor256(a, cache.xmm0, cache.xmm0, cache.xmm0);
        const bz_lp = try a.label();
        try a.bindRawLabel(bz_lp);
        try avx2.vmovdquStore(a, .rdi, 0, cache.xmm0);
        try a.addRegImm32(.rdi, 32);
        try a.subRegImm32(.rsi, 32);
        try a.cmpRegImm32(.rsi, 32);
        try a.jcc(.ae, bz_lp);
        try a.vzeroupper();
        try a.bindRawLabel(bz_done);
        try a.ret();
    }

    // B4 AVX2 256-bit bulk fill helpers (`bool-array-v1`)
    if (need_bool_fill_1bit) try emitBoolFillPacked(a, rtl, false);
    if (need_bool_fill_2bit) try emitBoolFillPacked(a, rtl, true);
    if (need_bool_fill_1byte) try emitBoolFill1Byte(a, rtl);

    // B5 AVX2 `vpsllvq + vpminud` periodic bitmask strided sweep helpers (`bool-array-v1`)
    if (need_bool_stride_1bit) try emitBoolStride(a, rtl, false);
    if (need_bool_stride_2bit) try emitBoolStride(a, rtl, true);
}

fn emitDenseCopyBytes(a: *CheckedAsm, hdr: Reg, mode: Reg, dst: Reg) !void {
    const m1 = try a.label();
    const m2 = try a.label();
    const m3 = try a.label();
    const dn = try a.label();
    try a.cmpRegImm32(mode, 0);
    try a.jcc(.ne, m1);
    try a.movRegMem(dst, hdr, Tbl.CAP); // 1-byte: old_cap
    try a.jmp(dn);
    try a.bindRawLabel(m1);
    try a.cmpRegImm32(mode, 1);
    try a.jcc(.ne, m2);
    try a.movRegMem(dst, hdr, Tbl.CAP); // 2-bit: (old_cap + 3) >> 2
    try a.addRegImm32(dst, 3);
    try a.shrRegImm8(dst, 2);
    try a.jmp(dn);
    try a.bindRawLabel(m2);
    try a.cmpRegImm32(mode, 2);
    try a.jcc(.ne, m3);
    try a.movRegMem(dst, hdr, Tbl.LEN_OR_MASK); // 1-bit: (old_len + 7) >> 3
    try a.addRegImm32(dst, 7);
    try a.shrRegImm8(dst, 3);
    try a.jmp(dn);
    try a.bindRawLabel(m3);
    try a.movRegMem(dst, hdr, Tbl.LEN_OR_MASK); // 8-byte: old_len << 3
    try a.shlRegImm8(dst, 3);
    try a.bindRawLabel(dn);
}

fn emitBytesToCap(a: *CheckedAsm, bytes_reg: Reg, mode: Reg) !void {
    const m1 = try a.label();
    const m2 = try a.label();
    const m3 = try a.label();
    const dn = try a.label();
    try a.cmpRegImm32(mode, 0);
    try a.jcc(.e, dn); // 1-byte: cap = bytes
    try a.bindRawLabel(m1);
    try a.cmpRegImm32(mode, 1);
    try a.jcc(.ne, m2);
    try a.shlRegImm8(bytes_reg, 2); // 2-bit: cap = bytes * 4
    try a.jmp(dn);
    try a.bindRawLabel(m2);
    try a.cmpRegImm32(mode, 2);
    try a.jcc(.ne, m3);
    try a.shlRegImm8(bytes_reg, 3); // 1-bit: cap = bytes * 8
    try a.jmp(dn);
    try a.bindRawLabel(m3);
    try a.shrRegImm8(bytes_reg, 3); // 8-byte: cap = bytes / 8
    try a.bindRawLabel(dn);
}

/// B4: `bool_fill_1bit` / `bool_fill_2bit(rdi = hdr, rsi = start, rdx = stop, rcx = val_state)`
/// Masked edge u64 words + 256-bit AVX2 `vmovdqu` interior loop (`vzeroupper` on exit).
fn emitBoolFillPacked(a: *CheckedAsm, rtl: *const RtLabels, comptime is_2bit: bool) !void {
    const lbl = if (is_2bit) rtl.bool_fill_2bit else rtl.bool_fill_1bit;
    const kind: layout.TableKind = if (is_2bit) .bool_2bit else .bool_1bit;
    try a.bindRawLabel(lbl);
    const done_early = try a.label();
    try a.cmpRegReg(.rsi, .rdx);
    try a.jcc(.g, done_early);

    try a.push(.rbx);
    try a.push(.r13);
    try a.push(.r14);
    try a.push(.r15);
    try a.movRegReg(.rbx, .rdi); // hdr
    try a.movRegReg(.r13, .rsi); // start (1-based)
    try a.movRegReg(.r14, .rdx); // stop (1-based)
    try a.movRegReg(.r15, .rcx); // val_state (0/1/2)

    // M1: For nil-fills on 2-bit tables, never allocate — clamp stop to existing min(LEN_OR_MASK, CAP).
    const fill_done = try a.label();
    if (is_2bit) {
        const bf_do_res = try a.label();
        const bf_after_res = try a.label();
        try a.testRegReg(.r15, .r15);
        try a.jcc(.ne, bf_do_res);
        try a.cmpQwordMemImm8(.rbx, Tbl.DATA_PTR, 0);
        try a.jcc(.e, fill_done);
        try a.movRegMem(.rax, .rbx, Tbl.LEN_OR_MASK);
        const bf_ck = try a.label();
        try a.cmpRegMem(.rax, .rbx, Tbl.CAP);
        try a.jcc(.be, bf_ck);
        try a.movRegMem(.rax, .rbx, Tbl.CAP);
        try a.bindRawLabel(bf_ck);
        const bf_lk = try a.label();
        try a.cmpRegReg(.r14, .rax);
        try a.jcc(.be, bf_lk);
        try a.movRegReg(.r14, .rax);
        try a.bindRawLabel(bf_lk);
        try a.cmpRegReg(.r13, .r14);
        try a.jcc(.g, fill_done);
        try a.jmp(bf_after_res);
        try a.bindRawLabel(bf_do_res);
        try a.movRegReg(.rdi, .rbx);
        try a.movRegReg(.rsi, .r14);
        try a.movRegImm32(.rdx, kind.reserveMode());
        try a.movRegImm32(.rcx, @backingInt(kind));
        try a.callLabel(rtl.dense_reserve);
        try a.bindRawLabel(bf_after_res);
    } else {
        try a.movRegReg(.rdi, .rbx);
        try a.movRegReg(.rsi, .r14);
        try a.movRegImm32(.rdx, kind.reserveMode());
        try a.movRegImm32(.rcx, @backingInt(kind));
        try a.callLabel(rtl.dense_reserve);
    }

    // Update LEN_OR_MASK = max(LEN_OR_MASK, stop) when storing non-nil
    const len_ok = try a.label();
    if (is_2bit) {
        try a.testRegReg(.r15, .r15);
        try a.jcc(.e, len_ok);
    }
    try a.cmpRegMem(.r14, .rbx, Tbl.LEN_OR_MASK);
    try a.jcc(.be, len_ok);
    try a.movMemReg(.rbx, Tbl.LEN_OR_MASK, .r14);
    try a.bindRawLabel(len_ok);

    // Build 64-bit word pattern in r10
    if (is_2bit) {
        try a.movRegImm64(.r10, 0x5555555555555555);
        try a.imulRegReg(.r10, .r15); // 0->0, 1->0x5555..., 2->0xAAAA...
    } else {
        try a.xorRegReg(.r10, .r10);
        const pat_done = try a.label();
        try a.cmpRegImm32(.r15, 2);
        try a.jcc(.ne, pat_done);
        try a.notReg(.r10); // ~0ULL for true
        try a.bindRawLabel(pat_done);
    }

    // a = r13 - 1, b = r14 - 1, w = DATA_PTR (rdi)
    try a.subRegImm32(.r13, 1);
    try a.subRegImm32(.r14, 1);
    try a.movRegMem(.rdi, .rbx, Tbl.DATA_PTR);

    // r8 = i = a >> shift, r9 = e = b >> shift
    const wshift: u8 = if (is_2bit) 5 else 6;
    const elem_mask: i32 = if (is_2bit) 31 else 63;
    try a.movRegReg(.r8, .r13);
    try a.shrRegImm8(.r8, wshift);
    try a.movRegReg(.r9, .r14);
    try a.shrRegImm8(.r9, wshift);

    // rax = lo = ~0ULL << ((a & elem_mask) * bits_per_elem)
    try a.movRegReg(.rcx, .r13);
    try a.andRegImm32(.rcx, elem_mask);
    if (is_2bit) try a.shlRegImm8(.rcx, 1);
    try a.movRegImm64(.rax, -1);
    try a.shlRegCl(.rax);

    // rdx = hi = ~0ULL >> ((64 - bits_per_elem) - ((b & elem_mask) * bits_per_elem))
    try a.movRegReg(.rsi, .r14);
    try a.andRegImm32(.rsi, elem_mask);
    if (is_2bit) try a.shlRegImm8(.rsi, 1);
    try a.movRegImm32(.rcx, if (is_2bit) 62 else 63);
    try a.subRegReg(.rcx, .rsi);
    try a.movRegImm64(.rdx, -1);
    try a.shrRegCl(.rdx);

    const multi_word = try a.label();
    try a.cmpRegReg(.r8, .r9);
    try a.jcc(.ne, multi_word);

    // Single-word masked write: w[i] = (w[i] & ~(lo & hi)) | (pat & (lo & hi))
    try a.andRegReg(.rax, .rdx); // m = lo & hi
    try a.movRegReg(.rcx, .rax);
    try a.notReg(.rcx); // ~m
    try a.loadRegMemSib(.rsi, .rdi, .r8, 8, false, 0);
    try a.andRegReg(.rsi, .rcx);
    try a.andRegReg(.rax, .r10);
    try a.orRegReg(.rsi, .rax);
    try a.storeMemSibReg(.rdi, .r8, 8, 0, .rsi);
    try a.jmp(fill_done);

    try a.bindRawLabel(multi_word);
    // First word: w[i] = (w[i] & ~lo) | (pat & lo)
    try a.movRegReg(.rcx, .rax);
    try a.notReg(.rcx);
    try a.loadRegMemSib(.rsi, .rdi, .r8, 8, false, 0);
    try a.andRegReg(.rsi, .rcx);
    try a.andRegReg(.rax, .r10);
    try a.orRegReg(.rsi, .rax);
    try a.storeMemSibReg(.rdi, .r8, 8, 0, .rsi);
    try a.incReg(.r8);

    // Interior words [r8 .. r9): AVX2 256-bit vmovdqu stores (4 u64 words/store) + scalar tail
    const last_word = try a.label();
    try a.cmpRegReg(.r8, .r9);
    try a.jcc(.ae, last_word);
    try a.movRegReg(.rcx, .r9);
    try a.subRegReg(.rcx, .r8); // nw = e - i
    try a.leaRegMemSib(.rsi, .rdi, .r8, 8, 0); // ptr = &w[i]
    const tail_u64 = try a.label();
    try a.cmpRegImm32(.rcx, 4);
    try a.jcc(.b, tail_u64);
    try a.movqXmmReg(cache.xmm0, .r10);
    try avx2.vpbroadcastq(a, cache.xmm0, cache.xmm0);
    const vec_lp = try a.label();
    try a.bindRawLabel(vec_lp);
    try avx2.vmovdquStore(a, .rsi, 0, cache.xmm0);
    try a.addRegImm32(.rsi, 32);
    try a.subRegImm32(.rcx, 4);
    try a.cmpRegImm32(.rcx, 4);
    try a.jcc(.ae, vec_lp);
    try a.vzeroupper();
    try a.bindRawLabel(tail_u64);
    const tail_lp = try a.label();
    try a.bindRawLabel(tail_lp);
    try a.testRegReg(.rcx, .rcx);
    try a.jcc(.e, last_word);
    try a.movMemReg(.rsi, 0, .r10);
    try a.addRegImm32(.rsi, 8);
    try a.subRegImm32(.rcx, 1);
    try a.jmp(tail_lp);

    // Last word: w[e] = (w[e] & ~hi) | (pat & hi)
    try a.bindRawLabel(last_word);
    try a.movRegReg(.rcx, .rdx);
    try a.notReg(.rcx);
    try a.loadRegMemSib(.rsi, .rdi, .r9, 8, false, 0);
    try a.andRegReg(.rsi, .rcx);
    try a.andRegReg(.rdx, .r10);
    try a.orRegReg(.rsi, .rdx);
    try a.storeMemSibReg(.rdi, .r9, 8, 0, .rsi);

    try a.bindRawLabel(fill_done);
    try a.pop(.r15);
    try a.pop(.r14);
    try a.pop(.r13);
    try a.pop(.rbx);
    try a.bindRawLabel(done_early);
    try a.ret();
}

/// B4: `bool_fill_1byte(rdi = hdr, rsi = start, rdx = stop, rcx = val_state)`
fn emitBoolFill1Byte(a: *CheckedAsm, rtl: *const RtLabels) !void {
    try a.bindRawLabel(rtl.bool_fill_1byte);
    const done_early = try a.label();
    try a.cmpRegReg(.rsi, .rdx);
    try a.jcc(.g, done_early);
    try a.push(.rbx);
    try a.push(.r13);
    try a.push(.r14);
    try a.push(.r15);
    try a.movRegReg(.rbx, .rdi);
    try a.movRegReg(.r13, .rsi);
    try a.movRegReg(.r14, .rdx);
    try a.movRegReg(.r15, .rcx);

    const dn = try a.label();
    const b8f_res = try a.label();
    const b8f_after = try a.label();
    try a.testRegReg(.r15, .r15);
    try a.jcc(.ne, b8f_res);
    try a.cmpQwordMemImm8(.rbx, Tbl.DATA_PTR, 0);
    try a.jcc(.e, dn);
    try a.movRegMem(.rax, .rbx, Tbl.LEN_OR_MASK);
    const b8f_ck = try a.label();
    try a.cmpRegMem(.rax, .rbx, Tbl.CAP);
    try a.jcc(.be, b8f_ck);
    try a.movRegMem(.rax, .rbx, Tbl.CAP);
    try a.bindRawLabel(b8f_ck);
    const b8f_lk = try a.label();
    try a.cmpRegReg(.r14, .rax);
    try a.jcc(.be, b8f_lk);
    try a.movRegReg(.r14, .rax);
    try a.bindRawLabel(b8f_lk);
    try a.cmpRegReg(.r13, .r14);
    try a.jcc(.g, dn);
    try a.jmp(b8f_after);
    try a.bindRawLabel(b8f_res);
    try a.movRegReg(.rdi, .rbx);
    try a.movRegReg(.rsi, .r14);
    try a.movRegImm32(.rdx, layout.TableKind.bool_1byte.reserveMode());
    try a.movRegImm32(.rcx, @backingInt(layout.TableKind.bool_1byte));
    try a.callLabel(rtl.dense_reserve);
    try a.bindRawLabel(b8f_after);

    const len_ok = try a.label();
    try a.testRegReg(.r15, .r15);
    try a.jcc(.e, len_ok);
    try a.cmpRegMem(.r14, .rbx, Tbl.LEN_OR_MASK);
    try a.jcc(.be, len_ok);
    try a.movMemReg(.rbx, Tbl.LEN_OR_MASK, .r14);
    try a.bindRawLabel(len_ok);

    try a.movRegMem(.rdi, .rbx, Tbl.DATA_PTR);
    try a.leaRegMemSib(.rdi, .rdi, .r13, 1, -1); // &buf[start - 1]
    try a.movRegReg(.rcx, .r14);
    try a.subRegReg(.rcx, .r13);
    try a.incReg(.rcx); // count = stop - start + 1

    try a.movRegImm64(.r10, 0x0101010101010101);
    try a.imulRegReg(.r10, .r15);

    const tail_q = try a.label();
    try a.cmpRegImm32(.rcx, 32);
    try a.jcc(.b, tail_q);
    try a.movqXmmReg(cache.xmm0, .r10);
    try avx2.vpbroadcastq(a, cache.xmm0, cache.xmm0);
    const vlp = try a.label();
    try a.bindRawLabel(vlp);
    try avx2.vmovdquStore(a, .rdi, 0, cache.xmm0);
    try a.addRegImm32(.rdi, 32);
    try a.subRegImm32(.rcx, 32);
    try a.cmpRegImm32(.rcx, 32);
    try a.jcc(.ae, vlp);
    try a.vzeroupper();

    try a.bindRawLabel(tail_q);
    const tail_b = try a.label();
    const qlp = try a.label();
    try a.bindRawLabel(qlp);
    try a.cmpRegImm32(.rcx, 8);
    try a.jcc(.b, tail_b);
    try a.movMemReg(.rdi, 0, .r10);
    try a.addRegImm32(.rdi, 8);
    try a.subRegImm32(.rcx, 8);
    try a.jmp(qlp);

    try a.bindRawLabel(tail_b);
    const blp = try a.label();
    try a.bindRawLabel(blp);
    try a.testRegReg(.rcx, .rcx);
    try a.jcc(.e, dn);
    try a.movByteMemReg(.rdi, 0, .r15);
    try a.incReg(.rdi);
    try a.subRegImm32(.rcx, 1);
    try a.jmp(blp);

    try a.bindRawLabel(dn);
    try a.pop(.r15);
    try a.pop(.r14);
    try a.pop(.r13);
    try a.pop(.rbx);
    try a.bindRawLabel(done_early);
    try a.ret();
}

/// B5: `bool_stride_1bit` / `bool_stride_2bit(rdi = hdr, rsi = start, rdx = stop, rcx = step, r8 = val_state)`
/// Exact AVX2 `vpsllvq + vpminud` periodic bitmask strided sweep for `2 <= step <= 64`,
/// tail-jumping to `B4` on `step == 1` and scalar fallback for `step > 64`.
fn emitBoolStride(a: *CheckedAsm, rtl: *const RtLabels, comptime is_2bit: bool) !void {
    const lbl = if (is_2bit) rtl.bool_stride_2bit else rtl.bool_stride_1bit;
    const fill_lbl = if (is_2bit) rtl.bool_fill_2bit else rtl.bool_fill_1bit;
    const kind: layout.TableKind = if (is_2bit) .bool_2bit else .bool_1bit;
    try a.bindRawLabel(lbl);
    const done_early = try a.label();
    try a.cmpRegReg(.rsi, .rdx);
    try a.jcc(.g, done_early);
    const not_unit = try a.label();
    try a.cmpRegImm32(.rcx, 1);
    try a.jcc(.ne, not_unit);
    try a.movRegReg(.rcx, .r8);
    try a.jmp(fill_lbl);

    try a.bindRawLabel(not_unit);
    try a.push(.rbx);
    try a.push(.r13);
    try a.push(.r14);
    try a.push(.r15);
    try a.subRegImm32(.rsp, 120); // [0..31]=ov, [32..63]=ca, [64..95]=cb, [96]=val_state (16B-aligned)
    try a.movRegReg(.rbx, .rdi); // hdr
    try a.movRegReg(.r13, .rsi); // start (1-based)
    try a.movRegReg(.r14, .rdx); // stop (1-based)
    try a.movRegReg(.r15, .rcx); // step (>= 2)
    try a.movMemReg(.rsp, 96, .r8); // val_state

    const stride_done = try a.label();
    if (is_2bit) {
        const bs_do_res = try a.label();
        const bs_after_res = try a.label();
        try a.cmpQwordMemImm8(.rsp, 96, 0);
        try a.jcc(.ne, bs_do_res);
        try a.cmpQwordMemImm8(.rbx, Tbl.DATA_PTR, 0);
        try a.jcc(.e, stride_done);
        try a.movRegMem(.rax, .rbx, Tbl.LEN_OR_MASK);
        const bs_ck = try a.label();
        try a.cmpRegMem(.rax, .rbx, Tbl.CAP);
        try a.jcc(.be, bs_ck);
        try a.movRegMem(.rax, .rbx, Tbl.CAP);
        try a.bindRawLabel(bs_ck);
        const bs_lk = try a.label();
        try a.cmpRegReg(.r14, .rax);
        try a.jcc(.be, bs_lk);
        try a.movRegReg(.r14, .rax);
        try a.bindRawLabel(bs_lk);
        try a.cmpRegReg(.r13, .r14);
        try a.jcc(.g, stride_done);
        try a.jmp(bs_after_res);
        try a.bindRawLabel(bs_do_res);
        try a.movRegReg(.rdi, .rbx);
        try a.movRegReg(.rsi, .r14);
        try a.movRegImm32(.rdx, kind.reserveMode());
        try a.movRegImm32(.rcx, @backingInt(kind));
        try a.callLabel(rtl.dense_reserve);
        const len_ok = try a.label();
        try a.cmpRegMem(.r14, .rbx, Tbl.LEN_OR_MASK);
        try a.jcc(.be, len_ok);
        try a.movMemReg(.rbx, Tbl.LEN_OR_MASK, .r14);
        try a.bindRawLabel(len_ok);
        try a.bindRawLabel(bs_after_res);
    } else {
        try a.movRegReg(.rdi, .rbx);
        try a.movRegReg(.rsi, .r14);
        try a.movRegImm32(.rdx, kind.reserveMode());
        try a.movRegImm32(.rcx, @backingInt(kind));
        try a.callLabel(rtl.dense_reserve);
    }

    try a.subRegImm32(.r13, 1); // a = start - 1
    try a.subRegImm32(.r14, 1); // b = stop - 1
    try a.movRegMem(.r9, .rbx, Tbl.DATA_PTR); // w

    const scalar_fb = try a.label();
    try a.cmpRegImm32(.r15, 64);
    try a.jcc(.a, scalar_fb);

    // 1. Build 64-bit base periodic mask m0: `m0 = (is_2bit ? 3 : 1); for (t = step*(1|2); t < 64; t <<= 1) m0 |= m0 << t`
    try a.movRegImm32(.rax, if (is_2bit) 3 else 1);
    try a.movRegReg(.rcx, .r15);
    if (is_2bit) try a.shlRegImm8(.rcx, 1);
    const m0_lp = try a.label();
    const m0_dn = try a.label();
    try a.bindRawLabel(m0_lp);
    try a.cmpRegImm32(.rcx, 64);
    try a.jcc(.ae, m0_dn);
    try a.movRegReg(.rdx, .rax);
    try a.shlRegCl(.rdx);
    try a.orRegReg(.rax, .rdx);
    try a.shlRegImm8(.rcx, 1);
    try a.jmp(m0_lp);
    try a.bindRawLabel(m0_dn);
    try a.movqXmmReg(cache.xmm0, .rax);
    try avx2.vpbroadcastq(a, cache.xmm0, cache.xmm0); // ymm0 = vm

    if (is_2bit) {
        try a.movRegImm64(.rax, 0x5555555555555555);
        try a.movRegMem(.rdx, .rsp, 96);
        try a.imulRegReg(.rax, .rdx);
        try a.movqXmmReg(cache.xmm12, .rax);
        try avx2.vpbroadcastq(a, cache.xmm12, cache.xmm12); // ymm12 = vp
    }

    // 2. Compute d = (32|64) % step, d4 = (128|256) % step, o0 = (a & (127|255)) % step
    try a.xorRegReg(.rdx, .rdx);
    try a.movRegImm32(.rax, if (is_2bit) 32 else 64);
    try a.divReg(.r15);
    try a.movRegReg(.r10, .rdx); // d

    try a.xorRegReg(.rdx, .rdx);
    try a.movRegImm32(.rax, if (is_2bit) 128 else 256);
    try a.divReg(.r15);
    try a.movRegReg(.r11, .rdx); // d4

    try a.movRegReg(.rax, .r13);
    try a.andRegImm32(.rax, if (is_2bit) 127 else 255);
    try a.xorRegReg(.rdx, .rdx);
    try a.divReg(.r15);
    try a.movRegReg(.rax, .rdx); // o0

    // Populate 4-lane ov at [rsp + 0..31]
    inline for (0..4) |lane| {
        try a.movRegReg(.rdx, .rax);
        if (is_2bit) try a.shlRegImm8(.rdx, 1);
        try a.movMemReg(.rsp, @intCast(lane * 8), .rdx);
        if (lane < 3) {
            const o_ok = try a.label();
            try a.subRegReg(.rax, .r10);
            try a.jcc(.ae, o_ok);
            try a.addRegReg(.rax, .r15);
            try a.bindRawLabel(o_ok);
        }
    }
    try avx2.vmovdquLoad(a, cache.xmm1, .rsp, 0); // ymm1 = ov

    // ymm2 = vsub = { sb, 0, sb, 0, ... }, ymm3 = vadd = { ad, 0, ad, 0, ... }
    try a.movRegReg(.rax, .r11); // d4
    if (is_2bit) try a.shlRegImm8(.rax, 1);
    try a.movqXmmReg(cache.xmm2, .rax);
    try avx2.vpbroadcastq(a, cache.xmm2, cache.xmm2);

    try a.movRegReg(.rax, .r15);
    try a.subRegReg(.rax, .r11); // step - d4
    if (is_2bit) try a.shlRegImm8(.rax, 1);
    try a.movqXmmReg(cache.xmm3, .rax);
    try avx2.vpbroadcastq(a, cache.xmm3, cache.xmm3);

    // 3. Edge masks ma (ymm5) and mb (ymm6) via variable shifts on ones (ymm4)
    try a.movRegReg(.r10, .r13);
    try a.andRegImm32(.r10, if (is_2bit) 127 else 255);
    if (is_2bit) try a.shlRegImm8(.r10, 1); // ta

    try a.movRegReg(.r11, .r14);
    try a.andRegImm32(.r11, if (is_2bit) 127 else 255);
    if (is_2bit) {
        try a.shlRegImm8(.r11, 1);
        try a.addRegImm32(.r11, 2);
    } else {
        try a.addRegImm32(.r11, 1);
    } // tb

    try a.xorRegReg(.rdx, .rdx);
    inline for (0..4) |lane| {
        try a.movRegReg(.rax, .r10);
        if (lane > 0) try a.subRegImm32(.rax, @intCast(lane * 64));
        try a.testRegReg(.rax, .rax);
        try a.cmovccRegReg(.s, .rax, .rdx);
        try a.movMemReg(.rsp, @intCast(32 + lane * 8), .rax);

        try a.movRegImm32(.rax, @intCast((lane + 1) * 64));
        try a.subRegReg(.rax, .r11);
        try a.testRegReg(.rax, .rax);
        try a.cmovccRegReg(.s, .rax, .rdx);
        try a.movMemReg(.rsp, @intCast(64 + lane * 8), .rax);
    }
    try avx2.vpcmpeqq(a, cache.xmm4, cache.xmm4, cache.xmm4); // ones = ~0ULL
    try avx2.vmovdquLoad(a, cache.xmm5, .rsp, 32);
    try avx2.vpsllvq(a, cache.xmm5, cache.xmm4, cache.xmm5); // ma
    try avx2.vmovdquLoad(a, cache.xmm6, .rsp, 64);
    try avx2.vpsrlvq(a, cache.xmm6, cache.xmm4, cache.xmm6); // mb

    // 4. Vector pointer bounds p (rdi) and e (rsi)
    const vec_shift: u8 = if (is_2bit) 7 else 8;
    try a.movRegReg(.rdi, .r13);
    try a.shrRegImm8(.rdi, vec_shift);
    try a.shlRegImm8(.rdi, 5);
    try a.addRegReg(.rdi, .r9); // p
    try a.movRegReg(.rsi, .r14);
    try a.shrRegImm8(.rsi, vec_shift);
    try a.shlRegImm8(.rsi, 5);
    try a.addRegReg(.rsi, .r9); // e

    try avx2.vmovdquLoad(a, cache.xmm7, .rdi, 0); // old_first
    try avx2.vmovdquLoad(a, cache.xmm8, .rsi, 0); // old_last

    // 5. Hot AVX2 sweep loop (cur = rcx from p to e inclusive, +32 bytes/iter)
    try a.movRegReg(.rcx, .rdi);
    if (is_2bit) {
        const vlp = try a.label();
        try a.bindRawLabel(vlp);
        try avx2.vmovdquLoad(a, cache.xmm9, .rcx, 0);
        try avx2.vpsllvq(a, cache.xmm10, cache.xmm0, cache.xmm1);
        try avx2.vpxor256(a, cache.xmm11, cache.xmm9, cache.xmm12);
        try avx2.vpand(a, cache.xmm11, cache.xmm11, cache.xmm10);
        try avx2.vpxor256(a, cache.xmm9, cache.xmm9, cache.xmm11);
        try avx2.vmovdquStore(a, .rcx, 0, cache.xmm9);
        try avx2.vpsubd(a, cache.xmm10, cache.xmm1, cache.xmm2);
        try avx2.vpaddd(a, cache.xmm11, cache.xmm1, cache.xmm3);
        try avx2.vpminud(a, cache.xmm1, cache.xmm10, cache.xmm11);
        try a.addRegImm32(.rcx, 32);
        try a.cmpRegReg(.rcx, .rsi);
        try a.jcc(.be, vlp);
    } else {
        const vlp_false = try a.label();
        const vlp_done = try a.label();
        try a.cmpQwordMemImm8(.rsp, 96, 2);
        try a.jcc(.ne, vlp_false);
        const vlp_t = try a.label();
        try a.bindRawLabel(vlp_t);
        try avx2.vmovdquLoad(a, cache.xmm9, .rcx, 0);
        try avx2.vpsllvq(a, cache.xmm10, cache.xmm0, cache.xmm1);
        try avx2.vpor(a, cache.xmm9, cache.xmm9, cache.xmm10);
        try avx2.vmovdquStore(a, .rcx, 0, cache.xmm9);
        try avx2.vpsubd(a, cache.xmm10, cache.xmm1, cache.xmm2);
        try avx2.vpaddd(a, cache.xmm11, cache.xmm1, cache.xmm3);
        try avx2.vpminud(a, cache.xmm1, cache.xmm10, cache.xmm11);
        try a.addRegImm32(.rcx, 32);
        try a.cmpRegReg(.rcx, .rsi);
        try a.jcc(.be, vlp_t);
        try a.jmp(vlp_done);

        try a.bindRawLabel(vlp_false);
        const vlp_f = try a.label();
        try a.bindRawLabel(vlp_f);
        try avx2.vmovdquLoad(a, cache.xmm9, .rcx, 0);
        try avx2.vpsllvq(a, cache.xmm10, cache.xmm0, cache.xmm1);
        try avx2.vpandn(a, cache.xmm9, cache.xmm10, cache.xmm9);
        try avx2.vmovdquStore(a, .rcx, 0, cache.xmm9);
        try avx2.vpsubd(a, cache.xmm10, cache.xmm1, cache.xmm2);
        try avx2.vpaddd(a, cache.xmm11, cache.xmm1, cache.xmm3);
        try avx2.vpminud(a, cache.xmm1, cache.xmm10, cache.xmm11);
        try a.addRegImm32(.rcx, 32);
        try a.cmpRegReg(.rcx, .rsi);
        try a.jcc(.be, vlp_f);
        try a.bindRawLabel(vlp_done);
    }

    // 6. Edge blends: *p = (old_first & ~ma) | (*p & ma); *e = (old_last & ~mb) | (*e & mb)
    try avx2.vmovdquLoad(a, cache.xmm9, .rdi, 0);
    try avx2.vpand(a, cache.xmm9, cache.xmm9, cache.xmm5);
    try avx2.vpandn(a, cache.xmm10, cache.xmm5, cache.xmm7);
    try avx2.vpor(a, cache.xmm9, cache.xmm9, cache.xmm10);
    try avx2.vmovdquStore(a, .rdi, 0, cache.xmm9);

    try avx2.vmovdquLoad(a, cache.xmm9, .rsi, 0);
    try avx2.vpand(a, cache.xmm9, cache.xmm9, cache.xmm6);
    try avx2.vpandn(a, cache.xmm10, cache.xmm6, cache.xmm8);
    try avx2.vpor(a, cache.xmm9, cache.xmm9, cache.xmm10);
    try avx2.vmovdquStore(a, .rsi, 0, cache.xmm9);

    try a.vzeroupper();
    try a.jmp(stride_done);

    // Scalar fallback for step > 64 (0-based a = r13, b = r14, step = r15, w = r9)
    try a.bindRawLabel(scalar_fb);
    try a.movRegMem(.r8, .rsp, 96); // val_state
    const sf_lp = try a.label();
    try a.bindRawLabel(sf_lp);
    try a.cmpRegReg(.r13, .r14);
    try a.jcc(.a, stride_done);
    if (is_2bit) {
        try a.movRegReg(.rdx, .r13);
        try a.shrRegImm8(.rdx, 5);
        try a.movRegReg(.rcx, .r13);
        try a.andRegImm32(.rcx, 31);
        try a.shlRegImm8(.rcx, 1);
        try a.loadRegMemSib(.rax, .r9, .rdx, 8, false, 0);
        try a.movRegImm32(.r10, 3);
        try a.shlRegCl(.r10);
        try a.notReg(.r10);
        try a.andRegReg(.rax, .r10);
        try a.movRegReg(.r10, .r8);
        try a.shlRegCl(.r10);
        try a.orRegReg(.rax, .r10);
        try a.storeMemSibReg(.r9, .rdx, 8, 0, .rax);
    } else {
        const sf_clr = try a.label();
        const sf_nxt = try a.label();
        try a.cmpRegImm32(.r8, 2);
        try a.jcc(.ne, sf_clr);
        try a.btsMemReg(.r9, 0, .r13);
        try a.jmp(sf_nxt);
        try a.bindRawLabel(sf_clr);
        try a.btrMemReg(.r9, 0, .r13);
        try a.bindRawLabel(sf_nxt);
    }
    try a.addRegReg(.r13, .r15);
    try a.jmp(sf_lp);

    try a.bindRawLabel(stride_done);
    try a.addRegImm32(.rsp, 120);
    try a.pop(.r15);
    try a.pop(.r14);
    try a.pop(.r13);
    try a.pop(.rbx);
    try a.bindRawLabel(done_early);
    try a.ret();
}

// ---------------------------------------------------------------------------
// 6. Static Read-Only Data Pool (`.rodata` strings, path, G6 pow tables)
// ---------------------------------------------------------------------------

fn emitStaticStrObj(a: *CheckedAsm, lbl: Label, bytes: []const u8) !void {
    if (!a.isLabelReferenced(lbl)) return;
    try a.emitAlign(8);
    try a.bindRawLabel(lbl);
    try a.emitDataU64(bytes.len);
    try a.emitDataU32(StrObj.hashBytes(bytes));
    try a.emitDataU32(0);
    try a.emitDataBytes(bytes);
    try a.emitDataU8(0);
}

pub fn emitAll(
    a: *CheckedAsm,
    prog: *const cfg.Program,
    lay: *const layout.LayoutResult,
    rtl: *const RtLabels,
) !void {
    try a.flushAll();
    const log_tab_lbl = try a.label();

    // Reverse-dependency emission order for exact reachability DCE via `isLabelReferenced`:
    // exit_ok -> Table -> Math -> String -> Print/Arg -> Memory -> Rodata.
    try emitExitOk(a, rtl);
    try emitTableHelpers(a, lay, rtl);
    try emitMathHelpers(a, rtl, log_tab_lbl);
    try emitStringHelpers(a, rtl);
    try emitPrintAndArgHelpers(a, rtl);
    try emitMemoryHelpers(a, rtl);

    // Emit `.rodata` pools (only referenced objects)
    if (a.isLabelReferenced(rtl.path_label)) {
        try a.emitAlign(8);
        try a.bindRawLabel(rtl.path_label);
        try a.emitDataBytes(prog.path);
        try a.emitDataU8(0);
    }

    try emitStaticStrObj(a, rtl.str_nil, "nil");
    try emitStaticStrObj(a, rtl.str_number, "number");
    try emitStaticStrObj(a, rtl.str_boolean, "boolean");
    try emitStaticStrObj(a, rtl.str_string, "string");
    try emitStaticStrObj(a, rtl.str_table, "table");
    try emitStaticStrObj(a, rtl.str_function, "function");
    try emitStaticStrObj(a, rtl.str_true, "true");
    try emitStaticStrObj(a, rtl.str_false, "false");

    for (prog.strings, 0..) |s, sid| {
        try emitStaticStrObj(a, rtl.str_labels[sid], s);
    }

    if (a.isLabelReferenced(log_tab_lbl)) {
        try a.emitAlign(16);
        try a.bindRawLabel(log_tab_lbl);
        for (zig_log_tab) |e| {
            try a.emitDataU64(@bitCast(e.invc));
            try a.emitDataU64(@bitCast(e.logc));
            try a.emitDataU64(@bitCast(e.chi));
            try a.emitDataU64(@bitCast(e.clo));
        }
    }
}
