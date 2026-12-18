"""
Tests unitaires — dimensions d'affichage (#45)

Une vidéo de téléphone filmée à la verticale est encodée en flux paysage avec une rotation
d'affichage. ffmpeg applique cette rotation au transcodage : le toolkit doit annoncer les
dimensions d'AFFICHAGE, pas les dimensions codées, et mesurer la variante qu'il produit.
"""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent.parent))

from src.ffprobe import ProbeError, VideoInfo, _parse_probe_data
from src.processor import _variant_dims


def probe_data(width=1920, height=1080, side_data=None, tags=None, sar=None):
    stream = {
        "codec_type": "video", "codec_name": "h264",
        "width": width, "height": height, "r_frame_rate": "30/1",
    }
    if side_data is not None:
        stream["side_data_list"] = side_data
    if tags is not None:
        stream["tags"] = tags
    if sar is not None:
        stream["sample_aspect_ratio"] = sar
    return {"format": {"duration": "10.0", "size": "1000", "format_name": "mov,mp4"},
            "streams": [stream]}


def dims(data):
    info = _parse_probe_data("x.mp4", data)
    return info.width, info.height


class TestDisplayDims:
    def test_no_rotation_unchanged(self):
        assert dims(probe_data()) == (1920, 1080)

    def test_display_matrix_minus_90_swaps(self):
        assert dims(probe_data(side_data=[{"side_data_type": "Display Matrix", "rotation": -90}])) == (1080, 1920)

    def test_display_matrix_90_swaps(self):
        assert dims(probe_data(side_data=[{"side_data_type": "Display Matrix", "rotation": 90}])) == (1080, 1920)

    def test_display_matrix_180_unchanged(self):
        assert dims(probe_data(side_data=[{"side_data_type": "Display Matrix", "rotation": 180}])) == (1920, 1080)

    def test_legacy_rotate_tag(self):
        assert dims(probe_data(tags={"rotate": "270"})) == (1080, 1920)

    def test_non_square_sar_widens(self):
        assert dims(probe_data(720, 576, sar="64:45")) == (1024, 576)

    def test_square_or_unknown_sar_unchanged(self):
        assert dims(probe_data(sar="1:1")) == (1920, 1080)
        assert dims(probe_data(sar="0:1")) == (1920, 1080)

    def test_coded_size_kept(self):
        info = _parse_probe_data("x.mp4", probe_data(side_data=[{"side_data_type": "Display Matrix", "rotation": -90}]))
        assert (info.coded_width, info.coded_height) == (1920, 1080)
        assert info.rotation == 270


class TestVariantDims:
    def _info(self, w, h):
        return VideoInfo(path="v.mp4", width=w, height=h, duration=1.0, video_codec="h264",
                         audio_codec="aac", video_bitrate=0, audio_bitrate=0, fps=30.0,
                         size=0, container="mp4")

    def test_measured_size_wins(self):
        assert _variant_dims(lambda p: self._info(270, 480), "v.mp4", 852, 480) == (270, 480)

    def test_fallback_when_probe_fails(self):
        def boom(p):
            raise ProbeError("échec")
        assert _variant_dims(boom, "v.mp4", 852, 480) == (852, 480)
