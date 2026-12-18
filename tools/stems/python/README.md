## Stems test fixtures (`make_fixtures.py`, BL-189f3)

`make_fixtures.py` writes every committed file in `HomeRec/HomeRecTests/Fixtures/Stems/`: the
synthetic stand-in Core ML models the stem engine is tested with, and `MANIFEST.sha256`. It is
the only generator for that folder (00-review.md ruling #9).

- **No weights.** Each stand-in is a few MIL ops with analytic constants (gains, binary band masks,
  small fixed matrices). Nothing is trained, downloaded or derived from Demucs.
- **The real model's interface.** Inputs `mix` `[1,2,L]` then `spec` `[1,4,F,T]`; outputs
  `spec_out` `[1,S,4,F,T]` then `wave_out` `[1,S,2,L]`; the same `homerec.*` string metadata
  (`cac-stft-htdemucs-v1`, sources `drums,bass,other,vocals`). Only the segment differs: 0.5 s
  (`L` = 22 050, `T` = 22) instead of 7.8 s.
- **`.aar` only.** A `.mlpackage` anywhere under `HomeRec/` would be compiled into a target by
  Xcode's synchronized groups, so packages never leave the script's temporary folder.
- **Checked before writing.** Every model is run through Core ML (CPU) and compared with the
  script's NumPy `reference()`; the Swift oracles in `HomeRecTests/Stems/StemFixtures.swift`
  mirror the same definitions and constants, and must change with them.
- **Deterministic.** Two runs give byte-identical files (sorted canonical protobuf, fixed
  `Manifest.json` identifiers, a self-written archive with no owners or times, stored blocks).
  `--check` regenerates into a temporary folder and compares against `MANIFEST.sha256`.
- **Budget:** at most 1.6 MB a file and 4 MB for the folder (about 70 KB today).

```sh
<venv>/bin/python -I tools/stems/python/make_fixtures.py          # regenerate (from the repo root)
<venv>/bin/python -I tools/stems/python/make_fixtures.py --check  # must print OK
```

Regenerating is its own commit: give the command, the tool versions it prints, and why the
expected output changed (05 §2.4). `StemFixtureManifestTests` fails if a fixture and the
manifest disagree.

| File | What it is for |
|---|---|
| `standin-identity.aar` | each source returns the input; the e3 install happy path |
| `standin-gains.aar` | per-source gains, sum 1 over both branches |
| `standin-bands.aar` | binary frequency-band masks that partition the bins; time branch zero |
| `standin-mixer.aar` | in-graph normalisation, non-symmetric channel mixes, segment-dependent gain |
| `standin-nan.aar` | NaN whenever `mean(mix) > 0.5`, identity otherwise |
| `standin-shapeMismatch.aar` | `mix` is `L + 1` long while the metadata says `L` |
| `standin-corrupt.aar` | `model.mlmodel` overwritten: compiling fails |
| `standin-traversal.aar` | identity plus an entry `../escape.txt`: an extractor must refuse it |
