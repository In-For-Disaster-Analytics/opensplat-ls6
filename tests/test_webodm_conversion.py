import ast
import importlib.util
import json
from pathlib import Path
import struct
import shutil
import sys
import tempfile
import unittest
from unittest.mock import patch

import numpy as np
from PIL import Image

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
import prepare_webodm as preparation
import webodm_export as exporter


class ConversionTests(unittest.TestCase):
    def fixture(self, root):
        root.mkdir()
        Image.new('RGB', (20, 10), (12, 24, 36)).save(root / 'a.jpg')
        (root / 'cameras.json').write_text(json.dumps({'cam': {'width': 20, 'height': 10, 'focal': .7}}))
        (root / 'shots.geojson').write_text(json.dumps({'features': [{'properties': {
            'filename': 'a.jpg', 'camera': 'v2 cam', 'rotation': [.2, -.1, .3], 'translation': [101, 202, 3]}}]}))
        (root / 'cloud.laz').write_bytes(b'placeholder')
        manifest = {'schema_version': 1, 'input_format': 'webodm-assets', 'task_id': 'test',
                    'cameras_path': 'cameras.json', 'shots_path': 'shots.geojson',
                    'point_cloud_path': 'cloud.laz', 'rtc_offset': [100, 200], 'image_size': 10,
                    'images': [{'filename': 'a.jpg', 'path': 'a.jpg'}]}
        (root / 'webodm-input.json').write_text(json.dumps(manifest))
        return manifest

    def test_binary_pose_and_calibration(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'source'
            self.fixture(root)
            task = preparation.ManifestTask(root)
            cameras, shots, _, _ = exporter.load_scene(task, 10)
            self.assertEqual(shots[0]['center'], [1., 2., 3.])
            binary = exporter.write_cameras_bin(cameras)
            self.assertEqual(struct.unpack_from('<iiQQ', binary, 8), (1, 3, 10, 5))
            np.testing.assert_allclose(struct.unpack_from('<5d', binary, 32), [7, 5, 2.5, 0, 0], atol=1e-9)
            image = exporter.write_images_bin(shots)
            q = np.array(struct.unpack_from('<4d', image, 12))
            theta = np.linalg.norm([.2, -.1, .3])
            np.testing.assert_allclose(q, [np.cos(theta/2), * (np.array([.2,-.1,.3])/theta*np.sin(theta/2))], atol=1e-9)

    def test_strict_scene_inputs(self):
        for change in ('unknown-camera', 'nonfinite', 'missing-image', 'escape', 'unsupported-camera', 'duplicate'):
            with self.subTest(change=change), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp) / 'source'
                m = self.fixture(root)
                if change == 'unknown-camera':
                    p = json.loads((root/'shots.geojson').read_text()); p['features'][0]['properties']['camera']='missing'; (root/'shots.geojson').write_text(json.dumps(p))
                elif change == 'nonfinite': m['rtc_offset'] = [float('nan'), 0]
                elif change == 'missing-image': (root/'a.jpg').unlink()
                elif change == 'escape': m['images'][0]['path']='../outside.jpg'; (root.parent/'outside.jpg').write_bytes(b'x')
                elif change == 'duplicate': m['images'].append(m['images'][0])
                else: (root/'cameras.json').write_text(json.dumps({'cam': {'width':20,'height':10,'focal':.7,'projection_type':'spherical'}}))
                (root/'webodm-input.json').write_text(json.dumps(m))
                with self.assertRaises((ValueError, FileNotFoundError)):
                    preparation.ManifestTask(root)

    def test_multi_picture_jpegs_are_accepted_and_mismatches_name_the_image(self):
        # DJI cameras write JPEGs with an embedded second frame; Pillow reports them as MPO, not JPEG.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'source'
            self.fixture(root)
            primary, second = Image.new('RGB', (20, 10), (1, 2, 3)), Image.new('RGB', (2, 1))
            primary.save(root / 'a.jpg', format='MPO', save_all=True, append_images=[second])
            with Image.open(root / 'a.jpg') as im:
                self.assertEqual((im.format, im.size), ('MPO', (20, 10)))
            preparation.ManifestTask(root)   # accepted
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'source'
            self.fixture(root)
            Image.new('RGB', (10, 20)).save(root / 'a.jpg')   # rotated relative to the camera
            with self.assertRaisesRegex(ValueError, r'Image a\.jpg is JPEG 10x20 but camera v2 cam is 20x10'):
                preparation.ManifestTask(root)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'source'
            self.fixture(root)
            Image.new('RGB', (20, 10)).save(root / 'a.jpg', format='PNG')   # wrong container, right size
            with self.assertRaisesRegex(ValueError, r'Image a\.jpg is PNG 20x10'):
                preparation.ManifestTask(root)

    @unittest.skipUnless(shutil.which('pdal'), 'PDAL is required for runtime integration test')
    def test_preparation_real_pdal_and_colmap_layout(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)/'source'; self.fixture(root)
            # PDAL reads a tiny ASCII PLY as the colored source cloud.
            cloud = root/'cloud.ply'
            cloud.write_text('ply\nformat ascii 1.0\nelement vertex 1\nproperty double x\nproperty double y\nproperty double z\nproperty uchar red\nproperty uchar green\nproperty uchar blue\nend_header\n101 202 3 12 24 36\n')
            m=json.loads((root/'webodm-input.json').read_text());m['point_cloud_path']='cloud.ply'; (root/'webodm-input.json').write_text(json.dumps(m))
            out=Path(tmp)/'out'; report=preparation.prepare(root,out)
            self.assertEqual(report['sparse_point_count'],1)
            self.assertEqual(report['seed_points'],125000)
            with Image.open(out/'images/a.jpg') as im: self.assertEqual(im.size,(10,5))
            points=(out/'sparse/0/points3D.bin').read_bytes()
            np.testing.assert_allclose(struct.unpack_from('<3d',points,16),[1,2,3],atol=1e-6)
            self.assertEqual(struct.unpack_from('<3B',points,40),(12,24,36))
            self.assertTrue((out/'sparse/0/cameras.bin').is_file())
            self.assertTrue((out/'sparse/0/images.bin').is_file())

    def test_seed_points_come_from_the_manifest_and_are_bounded(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)/'source'; manifest = self.fixture(root)
            self.assertEqual(preparation.ManifestTask(root).seed_points, 125000)
            manifest['seed_points'] = 500000; (root/'webodm-input.json').write_text(json.dumps(manifest))
            self.assertEqual(preparation.ManifestTask(root).seed_points, 500000)
            seen = {}
            original = preparation.exporter.prepare_export
            preparation.exporter.prepare_export = lambda task, out, **kw: seen.update(kw) or (_ for _ in ()).throw(RuntimeError('stop'))
            try:
                with self.assertRaises(RuntimeError): preparation.prepare(root, Path(tmp)/'out')
            finally: preparation.exporter.prepare_export = original
            self.assertEqual(seen, {'image_size': 10, 'seed_points': 500000})
            for bad in (9999, 2000001, '125000', 125000.0):
                manifest['seed_points'] = bad; (root/'webodm-input.json').write_text(json.dumps(manifest))
                with self.assertRaises(ValueError): preparation.ManifestTask(root)

    @unittest.skipUnless(shutil.which('pdal'), 'PDAL is required for runtime integration test')
    def test_empty_cloud_aborts_preparation(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)/'source'; self.fixture(root)
            cloud = root/'cloud.ply'
            cloud.write_text('ply\nformat ascii 1.0\nelement vertex 0\nproperty double x\nproperty double y\nproperty double z\nproperty uchar red\nproperty uchar green\nproperty uchar blue\nend_header\n')
            m=json.loads((root/'webodm-input.json').read_text());m['point_cloud_path']='cloud.ply'; (root/'webodm-input.json').write_text(json.dumps(m))
            with self.assertRaises(ValueError):
                preparation.prepare(root,Path(tmp)/'out')

    def test_sampled_cloud_is_written_next_to_the_output_and_a_short_body_is_named(self):
        # Run 2dd68846 (2026-12-01): under Apptainer --containall /tmp is a small tmpfs; pdal exited 0 with a
        # PLY shorter than its header and the reader only said "Truncated PLY file". The scratch file now
        # lives in the output directory and the size check explains the shortfall before reading.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)/'source'; self.fixture(root)
            out = Path(tmp)/'out'; out.mkdir()
            task = preparation.ManifestTask(root)
            written = {}
            header = (b'ply\nformat binary_little_endian 1.0\nelement vertex 10\nproperty double x\nproperty double y\n'
                      b'property double z\nproperty uchar red\nproperty uchar green\nproperty uchar blue\nend_header\n')
            class FakePdal:
                returncode = 0
                def __init__(self, cmd, **_):
                    written['ply'] = cmd[cmd.index('-o') + 1]
                    with open(written['ply'], 'wb') as f:
                        f.write(header + b'\0' * (3 * 27))   # 3 of the 10 declared points
                def communicate(self): return (b'', b'')
                def poll(self): return 0
                def wait(self, *_): return 0
                def kill(self): pass
            with patch.object(exporter.shutil, 'which', return_value='/usr/bin/pdal'), \
                 patch.object(exporter.subprocess, 'run', side_effect=Exception('no pdal info')), \
                 patch.object(exporter.subprocess, 'Popen', FakePdal):
                with self.assertRaises(ValueError) as caught:
                    exporter.prepare_export(task, str(out), image_size=10, seed_points=125000)
            message = str(caught.exception)
            self.assertIn('Truncated PLY file', message)
            self.assertIn('%d of %d bytes for 10 points' % (len(header) + 81, len(header) + 270), message)
            self.assertIn('temporary filesystem', message)
            self.assertTrue(written['ply'].startswith(str(out) + '/'), written['ply'])

    def test_resize_failure_propagates(self):
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaises(Exception):
                exporter.resize_image(str(Path(tmp)/'missing.jpg'),str(Path(tmp)/'out.jpg'),{'out_width':2,'out_height':2})


if __name__ == '__main__':
    unittest.main()
