#!/usr/bin/env python
"""Convert the HTDemucs network body to Core ML, in the BL-189a1 variants.

    python convert.py --variant all --out <models dir>

Writes, under --out (never inside a git repo):
    htdemucs-<variant>.mlpackage     the model, with the `homerec.*` contract metadata
    htdemucs-<variant>.aar           the same package as an LZFSE Apple Archive (download size)
    htdemucs-<variant>.convert.json  sizes, SHA-256s, settings and the compute plan (G9)
    contract.json                    human-readable mirror of the I/O contract

Variants (chapter 01, BL-189a1 R6):
    v1  FP32 compute, FP32 weights
    v2  FP16 compute (information only: the shipping decision is FP32 compute)
    v3  FP32 compute, int8 weights (linear_symmetric, per-channel)
    v3b FP32 compute, int8 weights (linear_symmetric, per-block 32: R6's fallback for v3)
    v4  FP32 compute, FP16-stored weights (constexpr_cast fp16 -> fp32 at load; R6's
        "FP16 const + cast" is kept as --v4-mechanism cast and is rejected by the compiler)

Deterministic: same weights + same versions -> byte-identical packages
(`--check-reproducible` converts twice and compares).
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import platform
import shutil
import subprocess
import sys
import tempfile
import time
from collections import Counter
from pathlib import Path

import numpy as np
import torch
import coremltools as ct
from coremltools.converters.mil import Builder as mb
from coremltools.converters.mil.frontend.torch import ops as _torch_ops
from coremltools.converters.mil.frontend.torch.torch_op_registry import register_torch_op
from coremltools.converters.mil.mil.scope import ScopeInfo

import contract
import htdemucs_core as h

VARIANTS = ("v1", "v2", "v3", "v3b", "v4")
V3B_BLOCK = 32  # R6: "try per-block 32 if per-channel fails G2"
V4_MIN_ELEMENTS = 2048  # consts above this size are stored as FP16 (R6)

VARIANT_NOTES = {
    "v1": "FP32 compute, FP32 weights",
    "v2": "FP16 compute, FP16 weights (information only)",
    "v3": "FP32 compute, int8 weights (linear_symmetric, per-channel)",
    "v3b": "FP32 compute, int8 weights (linear_symmetric, per-block 32)",
    "v4": "FP32 compute, FP16-stored weights widened to FP32",
}


# --- Workarounds for torch 2.16 + numpy 2.5 with coremltools 9.0 -----------------------
#
# 1. torch 2.16 no longer exports `torch.jit.trace`; the tracer itself is still
#    `torch.jit._trace.trace`, and it produces the TorchScript module coremltools 9.0 expects.
# 2. coremltools 9.0's `int`/`bool` cast handler calls `int(ndarray)` on a 1-element,
#    1-D constant. numpy 2.5 made that an error ("only 0-dimensional arrays can be converted
#    to Python scalars"). The override below is the same handler, taking `.item()` first.

def _trace(module, example_inputs):
    tracer = getattr(torch.jit, "trace", None) or torch.jit._trace.trace
    return tracer(module, example_inputs, check_trace=False)


def _cast(context, node, dtype, dtype_name):
    x = _torch_ops._get_inputs(context, node, expected=1)[0]
    if not (len(x.shape) == 0 or np.all([d == 1 for d in x.shape])):
        raise ValueError("input to cast must be either a scalar or a length 1 tensor")
    if x.can_be_folded_to_const():
        res = mb.const(val=dtype(np.asarray(x.val).reshape(-1)[0].item()), name=node.name)
    elif len(x.shape) > 0:
        res = mb.cast(x=mb.squeeze(x=x, name=node.name + "_item"), dtype=dtype_name, name=node.name)
    else:
        res = mb.cast(x=x, dtype=dtype_name, name=node.name)
    context.add(res, node.name)


@register_torch_op(torch_alias=["int"], override=True)
def _int(context, node):
    _cast(context, node, int, "int32")


@register_torch_op(torch_alias=["bool"], override=True)
def _bool(context, node):
    _cast(context, node, bool, "bool")


# --- Conversion -----------------------------------------------------------------------

def example_inputs(model):
    g = torch.Generator().manual_seed(0)
    mix = torch.randn(1, h.AUDIO_CHANNELS, h.SEGMENT_FRAMES, generator=g) * 0.3
    with torch.no_grad():
        spec = h.reference_spec(model, mix)
    return mix, spec


def trace_core(model):
    # Keep MultiheadAttention off its fused eval fast path (`_native_multi_head_attention`),
    # which the converter does not know.
    torch.backends.mha.set_fastpath_enabled(False)
    core = h.HTDemucsCore(model).eval()
    mix, spec = example_inputs(model)
    with torch.no_grad():
        traced = _trace(core, (mix, spec))
    return traced, mix, spec


def convert_base(traced, mix, spec, precision):
    return ct.convert(
        traced,
        inputs=[ct.TensorType(name=h.INPUT_MIX, shape=tuple(mix.shape), dtype=np.float32),
                ct.TensorType(name=h.INPUT_SPEC, shape=tuple(spec.shape), dtype=np.float32)],
        outputs=[ct.TensorType(name=h.OUTPUT_SPEC, dtype=np.float32),
                 ct.TensorType(name=h.OUTPUT_WAVE, dtype=np.float32)],
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.macOS15,
        compute_units=ct.ComputeUnit.CPU_AND_GPU,
        compute_precision=precision,
        skip_model_load=True,
    )


def quantize_int8(mlmodel, block_size: int | None):
    from coremltools.optimize.coreml import (OpLinearQuantizerConfig, OptimizationConfig,
                                             linear_quantize_weights)
    if block_size:
        op_config = OpLinearQuantizerConfig(mode="linear_symmetric", dtype="int8",
                                            granularity="per_block", block_size=block_size,
                                            weight_threshold=V4_MIN_ELEMENTS)
    else:
        op_config = OpLinearQuantizerConfig(mode="linear_symmetric", dtype="int8",
                                            granularity="per_channel",
                                            weight_threshold=V4_MIN_ELEMENTS)
    return linear_quantize_weights(mlmodel, OptimizationConfig(global_config=op_config))


def fp16_stored_weights(mlmodel, mechanism: str = "constexpr"):
    """V4: every FP32 const with more than V4_MIN_ELEMENTS elements is stored as FP16.

    mechanism "constexpr" (default): `constexpr_cast(fp16 -> fp32)`, materialised at load.
    mechanism "cast" (R6 as written): an FP16 `const` followed by a runtime `cast` to FP32.
    Core ML rejects it at load: `linear` (and `conv`) need const weights.
    The graph still computes in FP32; only the stored weight bytes halve. Returns the new
    model and a report (count, elements, how many values overflow or underflow FP16).
    """
    prog = mlmodel._mil_program
    report = {"mechanism": mechanism, "consts": 0, "elements": 0, "overflow": 0, "flushed_to_zero": 0, "max_abs": 0.0}
    for func in prog.functions.values():
        with func:
            for op in list(func.operations):
                if op.op_type != "const":
                    continue
                out = op.outputs[0]
                val = out.val
                if (not isinstance(val, np.ndarray) or val.dtype != np.float32
                        or val.size <= V4_MIN_ELEMENTS):
                    continue
                half = val.astype(np.float16)
                report["consts"] += 1
                report["elements"] += int(val.size)
                report["overflow"] += int(np.isinf(half).sum() - np.isinf(val).sum())
                report["flushed_to_zero"] += int(((half == 0) & (val != 0)).sum())
                report["max_abs"] = max(report["max_abs"], float(np.abs(val).max()))
                # Keep the replaced const's provenance scopes (the converter requires them).
                scopes = [ScopeInfo(source=src, data=list(data)) for src, data in op.scopes.items() if data]
                with mb.scope(*scopes):
                    if mechanism == "constexpr":
                        new = mb.constexpr_cast(source_val=half, output_dtype="fp32",
                                                name=op.name + "_fp16w", before_op=op)
                    else:
                        stored = mb.const(val=half, name=op.name + "_fp16w", before_op=op)
                        new = mb.cast(x=stored, dtype="fp32", name=op.name + "_fp32",
                                      before_op=op)
                func.replace_uses_of_var_after_op(anchor_op=op, old_var=out, new_var=new,
                                                  no_check_var_types=True)
                func.remove_ops([op])
    if report["overflow"]:
        raise RuntimeError(f"FP16 weight storage overflows: {report}")
    # Run only the backend lowering: the default pipeline would constant-fold the casts away.
    pipeline = ct.PassPipeline.EMPTY
    out_model = ct.convert(prog, convert_to="mlprogram",
                           minimum_deployment_target=ct.target.macOS15,
                           compute_units=ct.ComputeUnit.CPU_AND_GPU,
                           compute_precision=ct.precision.FLOAT32,
                           pass_pipeline=pipeline, skip_model_load=True)
    return out_model, report


def stamp(mlmodel, variant: str):
    md = mlmodel.user_defined_metadata
    for key in contract.VOLATILE_METADATA_KEYS:
        if key in md:
            del md[key]
    for key, value in contract.metadata().items():
        md[key] = value
    mlmodel.short_description = (f"HTDemucs network body ({VARIANT_NOTES[variant]}). "
                                 f"I/O contract {h.CONTRACT_ID}. Research-only weights; never commit.")
    mlmodel.author = "Meta Research (HTDemucs weights); conversion by tools/stems/python/convert.py"
    mlmodel.license = "Weights: research use only (Demucs pretrained models). Not for distribution."
    mlmodel.version = f"htdemucs-955717e8-{variant}"
    mlmodel.input_description[h.INPUT_MIX] = "Whole-track-normalised stereo chunk, [1, 2, 343980]"
    mlmodel.input_description[h.INPUT_SPEC] = "CaC spectrogram of `mix`, [1, 4 (L.re,L.im,R.re,R.im), 2048, 336]"
    mlmodel.output_description[h.OUTPUT_SPEC] = "Per-source CaC spectrogram, [1, 4 sources, 4, 2048, 336], de-normalised"
    mlmodel.output_description[h.OUTPUT_WAVE] = "Per-source time branch, [1, 4 sources, 2, 343980], de-normalised"
    return mlmodel


# --- Artefact facts ---------------------------------------------------------------------

def dir_bytes(path: Path) -> int:
    return sum(p.stat().st_size for p in path.rglob("*") if p.is_file())


def package_sha256(path: Path) -> str:
    """SHA-256 over (relative path, file SHA-256) of every file, sorted. Stable for a directory."""
    outer = hashlib.sha256()
    for p in sorted(q for q in path.rglob("*") if q.is_file()):
        rel = p.relative_to(path).as_posix()
        if rel == "Manifest.json":
            # Manifest.json carries random per-save item identifiers; hash its structure instead.
            data = json.loads(p.read_text())
            items = sorted((v["path"], v["digestType"] if "digestType" in v else "", v.get("author", ""))
                           for v in data.get("itemInfoEntries", {}).values())
            outer.update(f"{rel}\0{items}\n".encode())
            continue
        outer.update(f"{rel}\0{hashlib.sha256(p.read_bytes()).hexdigest()}\n".encode())
    return outer.hexdigest()


def file_sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def canonicalise_spec(package: Path) -> None:
    """Re-serialise model.mlmodel with sorted protobuf maps.

    coremltools writes protobuf maps (metadata, op attributes) in hash-seed-dependent
    order, so two processes produce different bytes for the same model. Deterministic
    serialisation makes the package content reproducible across runs.
    """
    from coremltools.proto import Model_pb2
    path = package / "Data" / "com.apple.CoreML" / "model.mlmodel"
    spec = Model_pb2.Model()
    spec.ParseFromString(path.read_bytes())
    path.write_bytes(spec.SerializeToString(deterministic=True))


def make_aar(package: Path, aar: Path) -> None:
    if aar.exists():
        aar.unlink()
    subprocess.run(["aa", "archive", "-d", str(package.parent), "-subdir", package.name,
                    "-o", str(aar), "-a", "lzfse"], check=True)


def compute_plan(package: Path, units: ct.ComputeUnit) -> dict:
    """Op placement from MLComputePlan for the compiled package (G9)."""
    from coremltools.models.compute_plan import MLComputePlan
    from coremltools.models.compute_device import (MLCPUComputeDevice, MLGPUComputeDevice,
                                                   MLNeuralEngineComputeDevice)

    def name(dev):
        if isinstance(dev, MLNeuralEngineComputeDevice):
            return "ane"
        if isinstance(dev, MLGPUComputeDevice):
            return "gpu"
        if isinstance(dev, MLCPUComputeDevice):
            return "cpu"
        return type(dev).__name__

    with tempfile.TemporaryDirectory() as tmp:
        compiled = ct.models.utils.compile_model(str(package), str(Path(tmp) / "m.mlmodelc"))
        plan = MLComputePlan.load_from_path(str(compiled), compute_units=units)
        main = plan.model_structure.program.functions["main"]
        preferred: Counter = Counter()
        by_type: dict[str, Counter] = {}
        supports_ane: Counter = Counter()
        weight: Counter = Counter()
        undetermined = 0
        for op in main.block.operations:
            usage = plan.get_compute_device_usage_for_mlprogram_operation(op)
            if usage is None:
                # consts and constexpr ops have no device; they are materialised at load.
                undetermined += 1
                continue
            dev = name(usage.preferred_compute_device)
            preferred[dev] += 1
            by_type.setdefault(op.operator_name, Counter())[dev] += 1
            if any(name(d) == "ane" for d in usage.supported_compute_devices):
                supports_ane[op.operator_name] += 1
            cost = plan.get_estimated_cost_for_mlprogram_operation(op)
            if cost is not None:
                weight[dev] += cost.weight
    return {
        "computeUnits": str(units),
        "preferred": dict(preferred),
        "noDevice": undetermined,
        "costWeightByDevice": {k: round(v, 4) for k, v in weight.items()},
        "byOpType": {k: dict(v) for k, v in sorted(by_type.items())},
        "opsThatCouldRunOnANE": dict(supports_ane),
    }


# --- Driver -------------------------------------------------------------------------------

def build_variant(variant: str, traced, mix, spec, v3_block: int | None, v4_mechanism: str):
    if variant == "v2":
        ml = convert_base(traced, mix, spec, ct.precision.FLOAT16)
        return ml, {}
    ml = convert_base(traced, mix, spec, ct.precision.FLOAT32)
    if variant == "v1":
        return ml, {}
    if variant in ("v3", "v3b"):
        block = v3_block or (V3B_BLOCK if variant == "v3b" else None)
        return quantize_int8(ml, block), {"granularity": f"per_block({block})" if block else "per_channel"}
    if variant == "v4":
        return fp16_stored_weights(ml, v4_mechanism)
    raise ValueError(variant)


def versions() -> dict:
    import demucs
    return {
        "python": platform.python_version(), "torch": torch.__version__,
        "coremltools": ct.__version__, "numpy": np.__version__, "demucs": demucs.__version__,
        "macOS": platform.mac_ver()[0], "machine": platform.machine(),
    }


def convert(variant: str, out: Path, model, traced, mix, spec, v3_block, plan: bool,
            v4_mechanism: str = "constexpr", suffix: str = "") -> dict:
    t0 = time.time()
    ml, extra = build_variant(variant, traced, mix, spec, v3_block, v4_mechanism)
    stamp(ml, variant)
    package = out / f"htdemucs-{variant}{suffix}.mlpackage"
    if package.exists():
        shutil.rmtree(package)
    ml.save(str(package))
    canonicalise_spec(package)
    seconds = time.time() - t0
    aar = out / f"htdemucs-{variant}{suffix}.aar"
    make_aar(package, aar)
    problems = contract.check_package(ml.get_spec())
    facts = {
        "variant": variant,
        "description": VARIANT_NOTES[variant],
        "package": package.name,
        "packageBytes": dir_bytes(package),
        "weightBytes": dir_bytes(package / "Data" / "com.apple.CoreML" / "weights"),
        "packageSHA256": package_sha256(package),
        "aar": aar.name,
        "aarBytes": aar.stat().st_size,
        "aarSHA256": file_sha256(aar),
        "convertSeconds": round(seconds, 1),
        "contractProblems": problems,
        "settings": {
            "trace": "torch.jit._trace.trace(check_trace=False), MHA fast path disabled",
            "convert_to": "mlprogram", "minimum_deployment_target": "macOS15",
            "compute_units": "CPU_AND_GPU",
            "compute_precision": "FLOAT16" if variant == "v2" else "FLOAT32",
            **extra,
        },
        "versions": versions(),
    }
    if plan:
        facts["computePlan"] = {
            "cpuAndGPU": compute_plan(package, ct.ComputeUnit.CPU_AND_GPU),
            "cpuOnly": compute_plan(package, ct.ComputeUnit.CPU_ONLY),
            "all_informationOnly": compute_plan(package, ct.ComputeUnit.ALL),
        }
    (out / f"htdemucs-{variant}{suffix}.convert.json").write_text(json.dumps(facts, indent=2) + "\n")
    return facts


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--variant", default="all", help="v1, v2, v3, v3b, v4 or all (comma-separated allowed)")
    ap.add_argument("--out", type=Path, required=True, help="output folder (outside any git repo)")
    ap.add_argument("--v3-block", type=int, default=None,
                    help="override the int8 block size (v3: per-channel by default; v3b: 32)")
    ap.add_argument("--v4-mechanism", choices=("constexpr", "cast"), default="constexpr",
                    help="how V4 widens FP16-stored weights: constexpr_cast (default) or the runtime "
                         "cast R6 describes, which the Core ML compiler rejects ('linear: Param "
                         "weight must be const')")
    ap.add_argument("--suffix", default="", help="append to package names (e.g. to keep a V4 alternative)")
    ap.add_argument("--no-plan", action="store_true", help="skip the MLComputePlan report")
    ap.add_argument("--check-reproducible", action="store_true",
                    help="convert each variant a second time into a temp folder and compare SHA-256s")
    args = ap.parse_args(argv)

    variants = VARIANTS if args.variant == "all" else tuple(args.variant.split(","))
    for v in variants:
        if v not in VARIANTS:
            ap.error(f"unknown variant {v}")
    out = args.out.resolve()
    if _inside_git_repo(out):
        ap.error(f"{out} is inside a git work tree; converted models must never be committed")
    out.mkdir(parents=True, exist_ok=True)

    torch.manual_seed(0)
    model = h.load_htdemucs()
    diff = h.check_core_matches_forward(model)
    print(f"core vs HTDemucs.forward max |diff| = {diff:.3g}")
    if diff > 1e-5:
        print("the extracted body no longer matches HTDemucs.forward", file=sys.stderr)
        return 1
    traced, mix, spec = trace_core(model)
    contract.write_contract_json(out / "contract.json")

    status = 0
    for v in variants:
        facts = convert(v, out, model, traced, mix, spec, args.v3_block, not args.no_plan,
                        args.v4_mechanism, args.suffix)
        plan = facts.get("computePlan", {}).get("cpuAndGPU", {}).get("preferred", {})
        print(f"{v}: {facts['packageBytes']/1e6:.1f} MB package, {facts['aarBytes']/1e6:.1f} MB aar, "
              f"sha256 {facts['packageSHA256'][:16]}..., plan(cpuAndGPU) {plan}, "
              f"contract {'OK' if not facts['contractProblems'] else facts['contractProblems']}")
        if facts["contractProblems"] or plan.get("ane", 0):
            status = 1
        if args.check_reproducible:
            with tempfile.TemporaryDirectory() as tmp:
                again = convert(v, Path(tmp), model, *trace_core(model), args.v3_block, False,
                                args.v4_mechanism, args.suffix)
            same = again["packageSHA256"] == facts["packageSHA256"]
            print(f"{v}: second conversion {'identical' if same else 'DIFFERENT'} "
                  f"({again['packageSHA256'][:16]}...)")
            facts["reproducible"] = same
            (out / f"htdemucs-{v}{args.suffix}.convert.json").write_text(json.dumps(facts, indent=2) + "\n")
            status |= 0 if same else 1
    return status


def _inside_git_repo(path: Path) -> bool:
    probe = path
    while not probe.exists():
        probe = probe.parent
    r = subprocess.run(["git", "-C", str(probe), "rev-parse", "--is-inside-work-tree"],
                       capture_output=True, text=True)
    if r.returncode != 0 or r.stdout.strip() != "true":
        return False
    # A git-ignored folder inside a repo is acceptable (e.g. the gitignored .claude/stems/).
    r = subprocess.run(["git", "-C", str(probe), "check-ignore", "-q", str(path)])
    return r.returncode != 0


if __name__ == "__main__":
    os.environ.setdefault("PYTHONHASHSEED", "0")
    sys.exit(main())
