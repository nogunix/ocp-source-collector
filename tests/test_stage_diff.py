"""Tests for opengrok/scripts/stage-diff.py (stage-sources.sh --dry-run diff)."""
import importlib.util
import os

HERE = os.path.dirname(os.path.abspath(__file__))
_spec = importlib.util.spec_from_file_location(
    "stage_diff", os.path.join(HERE, "..", "opengrok", "scripts", "stage-diff.py"))
sd = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(sd)


def _tree(root, spec):
    """spec: relpath -> "->target" (symlink) | text (file) | None (dir)."""
    for rel, val in spec.items():
        p = root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        if val is None:
            p.mkdir(exist_ok=True)
        elif val.startswith("->"):
            os.symlink(val[2:], p)
        else:
            p.write_text(val)


def test_layout_difference_is_not_a_change(tmp_path):
    # Published tree: project is a symlink into a generation dir.
    gen = tmp_path / "gen" / "g1"
    _tree(gen, {"ocp-4.20.1/etcd": "->/srv/sources-ocp4.20.1/git/etcd-1234567"})
    old = tmp_path / "old"
    old.mkdir()
    os.symlink(gen / "ocp-4.20.1", old / "ocp-4.20.1")
    # Dry-run build: real dir, same content.
    new = tmp_path / "new"
    _tree(new, {"ocp-4.20.1/etcd": "->/srv/sources-ocp4.20.1/git/etcd-1234567"})
    assert sd.diff(str(old), str(new)) == []


def test_added_removed_changed(tmp_path):
    old, new = tmp_path / "old", tmp_path / "new"
    _tree(old, {
        "gone/x": "->/a",
        "chg/link": "->/old-target",
        "chg/note.txt": "v1",
        "chg/sub": None,
        "chg/dropped": "->/d",
        ".hidden-tmp": "->/ignored",
    })
    _tree(new, {
        "added/x": "->/a",
        "chg/link": "->/new-target",
        "chg/note.txt": "v2",
        "chg/sub": None,
        "chg/extra": "->/e",
    })
    assert sd.diff(str(old), str(new)) == [
        "+ added",
        "~ chg  (+1 -1 ~2 entries)",
        "- gone",
    ]


def test_symlinked_dirs_are_not_descended(tmp_path):
    casket = tmp_path / "casket"
    _tree(casket, {"a.c": "int a;"})
    old, new = tmp_path / "old", tmp_path / "new"
    _tree(old, {"p/comp": "->" + str(casket)})
    _tree(new, {"p/comp": "->" + str(casket)})
    (casket / "b.c").write_text("changed inside the casket")
    assert sd.diff(str(old), str(new)) == []


def test_missing_old_root_reads_as_empty(tmp_path):
    new = tmp_path / "new"
    _tree(new, {"p/x": "->/a"})
    assert sd.diff(str(tmp_path / "nope"), str(new)) == ["+ p"]
    assert sd.signature(str(tmp_path / "nope")) == {}


def test_main(tmp_path, capsys):
    new = tmp_path / "new"
    _tree(new, {"p/x": "->/a"})
    assert sd.main([str(tmp_path / "old"), str(new)]) == 0
    out = capsys.readouterr()
    assert out.out == "+ p\n"
    assert "summary: 1 added, 0 removed, 0 changed" in out.err
    assert sd.main(["only-one"]) == 2
