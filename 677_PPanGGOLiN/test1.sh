#!/usr/bin/env bash
# Functional smoke test for PPanGGOLiN 2.3.3 with foss/2026.1.
# Usage: bash test_ppanggolin.sh [testingDataset directory] [CPU count]
# Load the PPanGGOLiN module before running this script.
set -euo pipefail

DATASET=${1:-PPanGGOLiN/testingDataset}
CPUS=${2:-${SLURM_CPUS_PER_TASK:-4}}
[[ $CPUS =~ ^[1-9][0-9]*$ ]] || { echo 'CPU count must be a positive integer' >&2; exit 1; }
DATASET=$(realpath "$DATASET")
[[ -s "$DATASET/genomes.gbff.list" ]] || { echo "Missing $DATASET/genomes.gbff.list" >&2; exit 1; }
WORK=$(mktemp -d "$PWD/ppanggolin-smoke.XXXXXX")
mkdir -p "$WORK/logs" "$WORK/tmp"
trap 'rc=$?; echo "Exit status: $rc; results and logs: $WORK"' EXIT
trap 'echo "FAILED at line $LINENO" >&2' ERR
cd "$WORK"
export OMP_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1 MKL_NUM_THREADS=1

run() {
    local stage=$1
    shift
    printf '\n=== %s ===\n' "$stage"
    printf '%q ' "$@"
    printf '\n'
    "$@" 2>&1 | tee "$WORK/logs/$stage.log"
    echo "PASS: $stage"
}

command -v ppanggolin
command -v python
run versions python - <<'PY'
import sys
from importlib.metadata import version
import ppanggolin, pandas, plotly, bokeh, pyrodigal, pyaragorn, pyroaring, gb_io, archspec

expected = {"ppanggolin": "2.3.3", "pandas": "3.0.3", "plotly": "7.0.0", "bokeh": "3.10.0"}
print("Python:", sys.version)
assert sys.version_info[:3] == (3, 14, 2), sys.version
for name, wanted in expected.items():
    actual = version(name)
    print(f"{name}: {actual}")
    assert actual == wanted, (name, actual, wanted)
for mod in (ppanggolin, pandas, plotly, bokeh, pyrodigal, pyaragorn, pyroaring, gb_io, archspec):
    print(f"{mod.__name__}: {mod.__file__}")
PY
run pip-check python -m pip check

# Convert the upstream annotation list to absolute paths, retaining circular contig columns.
run prepare-input python - "$DATASET" <<'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
rows = []
seen = set()
for line in (root / "genomes.gbff.list").read_text().splitlines():
    if not line.strip() or line.lstrip().startswith("#"):
        continue
    fields = line.rstrip().split("\t")
    if len(fields) < 2:
        fields = line.split()
    name, filename, *extra = fields
    path = (root / filename).resolve()
    assert path.is_file() and path.stat().st_size, f"Missing or empty input: {path}"
    assert name not in seen, f"Duplicate genome: {name}"
    seen.add(name)
    rows.append("\t".join([name, str(path), *extra]))
assert len(rows) >= 20, f"Expected at least 20 genomes, found {len(rows)}"
Path("genomes.tsv").write_text("\n".join(rows) + "\n")
print(f"Prepared {len(rows)} genomes")
PY

# Full analysis, including RGP/spot/module prediction, but defer the output plots.
run workflow ppanggolin all --anno genomes.tsv --output analysis --basename pangenome \
    --cpu "$CPUS" --tmpdir "$WORK/tmp" --no_flat_files
PAN="$WORK/analysis/pangenome.h5"
[[ -s "$PAN" ]] || { echo "Missing pangenome: $PAN" >&2; exit 1; }
run info ppanggolin info -p "$PAN" --content

# Plotly: exercise both normal figures and the dendrogram path.
run plotly ppanggolin draw -p "$PAN" --output plots --tile_plot --ucurve --add_dendrogram

# pandas: run the real rarefaction calculation, limiting resampling cost.
run rarefaction ppanggolin rarefaction -p "$PAN" --output rarefaction \
    --cpu "$CPUS" --min 1 --max 20 --depth 3 --seed 42

# Tabular exports and Bokeh: require actual hotspot figures, not just a successful CLI exit.
run export ppanggolin write_pangenome -p "$PAN" --output tables --csv --Rtab --stats --cpu "$CPUS"
run bokeh ppanggolin draw -p "$PAN" --output hotspots --draw_spots --spots all

run validate python - <<'PY'
from pathlib import Path
import pandas as pd
import tables

with tables.open_file("analysis/pangenome.h5") as pan:
    print("HDF5 root:", pan.root)
    assert len(pan.root._v_children) > 0, "Empty HDF5 file"

names = [line.split("\t", 1)[0] for line in Path("genomes.tsv").read_text().splitlines()]
root = Path("tables")
matrix = pd.read_csv(root / "matrix.csv", low_memory=False)
assert not matrix.empty, "Empty gene-family matrix"
assert set(names).issubset(matrix.columns), "Missing genomes in CSV matrix"
rtab = pd.read_csv(root / "gene_presence_absence.Rtab", sep="\t", index_col=0)
assert not rtab.empty and set(rtab.columns) == set(names), "Invalid presence/absence matrix"
assert len(rtab) == len(matrix), "Gene-family counts differ between CSV and Rtab"
assert rtab.isin([0, 1]).all().all(), "Rtab contains values other than 0 or 1"
assert (rtab.sum(axis=1) > 0).all(), "Gene family absent from every genome"
assert (rtab.sum(axis=0) > 0).all(), "Genome without gene families"
print(f"Verified {len(rtab)} gene families across {len(names)} genomes")
stats = pd.read_csv(root / "genomes_statistics.tsv", sep="\t", comment="#")
assert not stats.empty, "Empty genome statistics"
assert len(stats) == len(names), "Incorrect number of genomes in statistics"
assert stats["Genome_name"].is_unique, "Duplicate genomes in statistics"
assert set(stats["Genome_name"]) == set(names), "Genome names do not match"
assert (stats["Genes"] > 0).all(), "Genome without genes"
assert (stats["Families"] > 0).all(), "Genome without gene families"
print(f"Verified statistics for {len(stats)} genomes ({len(stats.columns)} columns)")

for filename in ("tile_plot.html", "Ushaped_plot.html"):
    path = Path("plots") / filename
    assert path.is_file() and path.stat().st_size, f"Missing plot: {path}"
    assert "Plotly.newPlot" in path.read_text(errors="replace"), f"Not a Plotly figure: {path}"
    print(f"Verified Plotly figure: {path}")

rare_files = [p for p in Path("rarefaction").rglob("*") if p.is_file() and p.stat().st_size]
assert rare_files, "No rarefaction outputs"
rare_plots = [
    p for p in rare_files
    if p.suffix == ".html" and "Plotly.newPlot" in p.read_text(errors="replace")
]
assert rare_plots, "No Plotly rarefaction figure detected"
print(f"Verified {len(rare_plots)} Plotly rarefaction figures")
print("Rarefaction outputs:", ", ".join(str(p) for p in rare_files))

spot_files = [p for p in Path("hotspots").rglob("*.html") if p.stat().st_size]
assert spot_files, "No hotspot HTML generated: Bokeh coverage not demonstrated"
bokeh_files = [p for p in spot_files if "Bokeh.embed" in p.read_text(errors="replace")]
assert bokeh_files, "No Bokeh figure detected: Bokeh coverage not demonstrated"
print(f"Verified {len(bokeh_files)} Bokeh hotspot HTML files")
PY

printf '\nPASS: PPanGGOLiN 2.3.3 compatibility smoke test\n'
