"""No database needed."""
import pytest

from skypoints import readers


def test_pipe_header_maps_columns_and_flags_short_rows(tmp_path):
    path = tmp_path / "a.txt"
    path.write_text("|H|Member_Name|Member_Id|Enrollment_Date|Country\n"
                    "|D|Elena|223457|20101012|USA\n|D|Bad|1|20101012\n")
    good, short = readers.read_members(path)
    assert good["member_id"] == "223457" and good["structural_error"] is None
    assert short["structural_error"] == "expected 4 fields, got 3"


@pytest.mark.parametrize("header", ["Member_Name|Member_Id", "|H|Member_Name|Member_Id|Surprise"])
def test_bad_header_rejects_file(tmp_path, header):
    path = tmp_path / "a.txt"
    path.write_text(header + "\n")
    with pytest.raises(readers.FileRejected):
        list(readers.read_members(path))


def test_file_name_specification(tmp_path):
    info = readers.parse_file_name(tmp_path / "SKYPOINTS_MEMBER_USA_20261214_010203.xlsx")
    assert (info.source, info.file_ts.hour) == ("USA", 1)
    with pytest.raises(readers.FileRejected):
        readers.parse_file_name(tmp_path / "USA.xlsx")


def test_single_json_object_as_in_spec(tmp_path):
    path = tmp_path / "r.json"
    path.write_text('{"member_id":"1","feed_date":"20240115","redemptions":[]}')
    assert len(readers.read_redemptions(path)) == 1
