"""Network-free tests for the Zoekt search backend in mcp/backends.py and
mcp/casket_mcp.py.
"""
import base64
import io
import json
import urllib.error
from unittest.mock import MagicMock, patch

import backends as be


def _mock_json_resp(payload: dict) -> MagicMock:
    body = json.dumps(payload).encode()
    return MagicMock(
        __enter__=MagicMock(return_value=io.BytesIO(body)),
        __exit__=MagicMock(return_value=False),
    )


class TestZoektUp:
    @patch("urllib.request.urlopen")
    def test_up_200(self, mock_urlopen):
        mock_urlopen.return_value = MagicMock()
        assert be.zoekt_up() is True

    @patch("urllib.request.urlopen")
    def test_up_http_error(self, mock_urlopen):
        mock_urlopen.side_effect = urllib.error.HTTPError(
            "url", 400, "Bad Request", {}, None)
        assert be.zoekt_up() is True

    @patch("urllib.request.urlopen")
    def test_down_connection_error(self, mock_urlopen):
        mock_urlopen.side_effect = ConnectionError("refused")
        assert be.zoekt_up() is False


class TestZoektSearch:
    def test_bad_mode(self):
        res = be.zoekt_search("invalid", "foo")
        assert res["backend"] == "zoekt"
        assert "bad mode" in res["error"]

    @patch("urllib.request.urlopen")
    def test_unreachable(self, mock_urlopen):
        mock_urlopen.side_effect = ConnectionError("refused")
        res = be.zoekt_search("full", "Compact")
        assert res["backend"] == "zoekt"
        assert "zoekt unreachable" in res["error"]

    @patch("urllib.request.urlopen")
    def test_full_mode_with_project_and_sources_mount(self, mock_urlopen, tmp_path, monkeypatch):
        srv = tmp_path / "srv"
        f = srv / "sources-ocp4.20.46" / "git" / "etcd" / "kv.go"
        f.parent.mkdir(parents=True)
        f.write_text("func Compact() {}\n")
        monkeypatch.setattr(be, "SRV", str(srv))
        monkeypatch.setattr(be, "OPENGROK_SRC", str(tmp_path / "og"))

        line_b64 = base64.b64encode(b"func Compact() {}\n").decode()
        mock_urlopen.return_value = _mock_json_resp({
            "Result": {
                "Duration": 2_500_000,
                "FileCount": 1,
                "MatchCount": 1,
                "Files": [{
                    "Repository": "sources-ocp4.20.46",
                    "FileName": "git/etcd/kv.go",
                    "Language": "Go",
                    "LineMatches": [{"LineNumber": 1, "Line": line_b64}],
                }],
            }
        })
        res = be.zoekt_search("full", "Compact", project="sources-ocp4.20.46",
                              max_results=10, ignore_case=False)
        assert res["backend"] == "zoekt"
        assert res["mode"] == "full"
        assert "case:yes" in res["zoekt_query"]
        assert "r:^sources\\-ocp4\\.20\\.46$" in res["zoekt_query"]
        assert res["count"] == 1
        assert res["stats"]["duration_ms"] == 2.5
        assert res["results"][0]["path"] == str(f.resolve())
        assert res["results"][0]["text"] == "func Compact() {}"

    @patch("urllib.request.urlopen")
    def test_def_mode_and_truncation_and_bad_base64(self, mock_urlopen, tmp_path, monkeypatch):
        og = tmp_path / "og"
        f = og / "ocp-4.20.46" / "kv.go"
        f.parent.mkdir(parents=True)
        f.write_text("x\n")
        monkeypatch.setattr(be, "OPENGROK_SRC", str(og))

        mock_urlopen.return_value = _mock_json_resp({
            "Result": {
                "Duration": 1_000_000,
                "FileCount": 2,
                "MatchCount": 3,
                "Files": [
                    {
                        "Repository": "ocp-4.20.46",
                        "FileName": "kv.go",
                        "Language": "Go",
                        "LineMatches": [
                            {"LineNumber": 10, "Line": "!!!not-base64!!!"},
                            {"LineNumber": 20, "Line": base64.b64encode(b"line2").decode()},
                        ],
                    },
                    {
                        "Repository": "ocp-4.20.46",
                        "FileName": "other.go",
                        "Language": "Go",
                        "LineMatches": [
                            {"LineNumber": 1, "Line": base64.b64encode(b"line3").decode()},
                        ],
                    },
                ],
            }
        })
        res = be.zoekt_search("def", "Compact", max_results=1)
        assert res["zoekt_query"] == "sym:Compact"
        assert res["count"] == 1
        assert res["results"][0]["line"] == 10
        assert res["results"][0]["text"] == "!!!not-base64!!!"


class TestSearchRoutingWithZoekt:
    @patch.object(be, "zoekt_search")
    @patch.object(be, "zoekt_up", return_value=True)
    def test_search_text_explicit_zoekt_up(self, _up, mock_zs):
        mock_zs.return_value = {"backend": "zoekt", "count": 1, "results": []}
        res = be.search_text("Compact", engine="zoekt", project="ocp-4.20.46")
        assert res["backend"] == "zoekt"
        mock_zs.assert_called_once_with("full", "Compact", "ocp-4.20.46", 100, True)

    @patch.object(be, "zoekt_up", return_value=False)
    def test_search_text_explicit_zoekt_down(self, _up):
        res = be.search_text("Compact", engine="zoekt")
        assert res["backend"] == "zoekt"
        assert "not running" in res["error"]

    @patch.object(be, "zoekt_search")
    @patch.object(be, "zoekt_up", return_value=True)
    @patch.object(be, "opengrok_up", return_value=False)
    def test_search_text_auto_falls_back_to_zoekt(self, _og, _zk, mock_zs):
        mock_zs.return_value = {"backend": "zoekt", "count": 2, "results": []}
        res = be.search_text("Compact", engine="auto")
        assert res["backend"] == "zoekt"

    @patch.object(be, "zoekt_search", return_value={"backend": "zoekt", "error": "boom"})
    @patch.object(be, "zoekt_up", return_value=True)
    @patch.object(be, "opengrok_up", return_value=False)
    def test_search_text_auto_zoekt_error_falls_through(self, _og, _zk, _zs):
        res = be.search_text("Compact", engine="auto")
        assert res["backend"] == "none"

    @patch.object(be, "zoekt_search")
    @patch.object(be, "zoekt_up", return_value=True)
    def test_search_symbol_explicit_zoekt_up(self, _zk, mock_zs):
        mock_zs.return_value = {"backend": "zoekt", "mode": "def", "count": 1, "results": []}
        res = be.search_symbol("Compact", project="ocp-4.20.46", engine="zoekt")
        assert res["backend"] == "zoekt"
        mock_zs.assert_called_once_with("def", "Compact", "ocp-4.20.46")

    @patch.object(be, "_rg_def_fallback")
    @patch.object(be, "zoekt_up", return_value=False)
    def test_search_symbol_explicit_zoekt_down_with_path(self, _zk, mock_rg):
        mock_rg.return_value = {"backend": "ripgrep", "count": 0, "results": []}
        res = be.search_symbol("Compact", path="/srv/sources-ocp4.20.46/git/etcd", engine="zoekt")
        assert res["backend"] == "ripgrep"

    @patch.object(be, "zoekt_up", return_value=False)
    def test_search_symbol_explicit_zoekt_down_no_path(self, _zk):
        res = be.search_symbol("Compact", engine="zoekt")
        assert res["backend"] == "zoekt"
        assert "not running" in res["error"]

    @patch.object(be, "opengrok_search", return_value={"backend": "opengrok", "error": "err"})
    @patch.object(be, "opengrok_up", return_value=True)
    def test_search_symbol_explicit_opengrok_error(self, _og, _ogs):
        res = be.search_symbol("Compact", engine="opengrok")
        assert res["backend"] == "opengrok"
        assert res["error"] == "err"

    @patch.object(be, "zoekt_search")
    @patch.object(be, "zoekt_up", return_value=True)
    @patch.object(be, "opengrok_up", return_value=False)
    def test_search_symbol_auto_falls_back_to_zoekt(self, _og, _zk, mock_zs):
        mock_zs.return_value = {"backend": "zoekt", "mode": "def", "count": 1, "results": []}
        res = be.search_symbol("Compact", engine="auto")
        assert res["backend"] == "zoekt"

    @patch.object(be, "zoekt_search", return_value={"backend": "zoekt", "error": "err"})
    @patch.object(be, "zoekt_up", return_value=True)
    @patch.object(be, "opengrok_up", return_value=False)
    def test_search_symbol_auto_zoekt_error_falls_through(self, _og, _zk, _zs):
        res = be.search_symbol("Compact", engine="auto")
        assert res["backend"] == "none"
