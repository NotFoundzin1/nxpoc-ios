"""frame_report.py against synthetic runs whose answers are known."""
import json, sys, tempfile, unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
import frame_report as fr


def write_frames(path, frame_ms_list, gpu_ms, dropped_every=0):
    t = 0.0
    with open(path, 'w') as f:
        f.write('# kind: nvn-per-frame\nframe\tname\tvalue\n')
        for i, ms in enumerate(frame_ms_list):
            f.write(f'{i}\tnvnQueueSubmit\t3\n')   # a call-count row, ignored
            f.write(f'{i}\t@t_s\t{t:.6f}\n{i}\t@frame_ms\t{ms}\n{i}\t@gpu_ms\t{gpu_ms}\n{i}\t@sub_cpu_ms\t2.5\n')
            f.write(f'{i}\t@presented_ms\t{-1 if dropped_every and i % dropped_every == 0 else ms}\n')
            t += ms / 1000.0


class FrameReport(unittest.TestCase):
    def test_lows_and_percentiles(self):
        with tempfile.TemporaryDirectory() as d:
            ms = [16.0] * 990 + [40.0] * 10          # 1% of frames at 40 ms
            write_frames(Path(d) / 'frames.tsv', ms, gpu_ms=10.0)
            out = Path(d) / 'r.json'
            self.assertEqual(fr.main(['--dir', d, '--json', str(out)]), 0)
            f = json.loads(out.read_text())['frames']
            self.assertEqual(f['frames'], 1000)
            self.assertAlmostEqual(f['fps_1pct_low'], 25.0, places=2)      # 1000 / 40
            self.assertAlmostEqual(f['fps_0_1pct_low'], 25.0, places=2)
            self.assertEqual(f['frame_ms_p50'], 16.0)
            self.assertEqual(f['frame_ms_p99.9'], 40.0)
            self.assertEqual(f['over_budget_1_5x'], 10)                   # 40 > 1.5 * 16.67
            self.assertEqual(f['bound'], 'neither (at target)')
            self.assertAlmostEqual(f['fps_avg'], 999 / ((990 * 16 + 9 * 40) / 1000), places=1)

    def test_gpu_bound_and_dropped(self):
        with tempfile.TemporaryDirectory() as d:
            write_frames(Path(d) / 'frames.tsv', [33.3] * 300, gpu_ms=31.0, dropped_every=100)
            f = fr.frame_section(fr.read_frames(Path(d) / 'frames.tsv', 0, float('inf')), 60)
            self.assertEqual(f['bound'], 'gpu')
            self.assertEqual(f['dropped'], 3)

    def test_window(self):
        with tempfile.TemporaryDirectory() as d:
            write_frames(Path(d) / 'frames.tsv', [10.0] * 1000, gpu_ms=5.0)   # 10 s
            sel = fr.read_frames(Path(d) / 'frames.tsv', 2.0, 4.0)
            self.assertEqual(len(sel), 200)

    def test_log_and_memstat(self):
        with tempfile.TemporaryDirectory() as d:
            Path(d, 'log.txt').write_text('\n'.join([
                '[RED] hle: unimplemented service fsp-srv cmd 0x1234',
                '[RED] hle: unimplemented service fsp-srv cmd 0x5678',
                '[RED] nvn: missing shader key 0xabc',
                'long frame 45.2 ms (gpu 30.1)', 'thermal state serious: frame step held at 30 fps']))
            Path(d, 'memstat.tsv').write_text('t\tfootprint_mb\tmetal_mb\tother\n1\t3000\t1200\tx\n2\t3500\t1100\ty\n')
            lg = fr.log_section(Path(d, 'log.txt'))
            self.assertEqual(lg['red_total'], 3)
            self.assertEqual(lg['unimplemented'], 2)
            self.assertEqual(lg['red_top'][0][1], 2)            # the two fsp-srv lines group together
            self.assertEqual(lg['long_frames'], 1)
            self.assertEqual(lg['thermal_lines'], 1)
            m = fr.memstat_section(Path(d, 'memstat.tsv'))
            self.assertEqual(m['peaks'], {'footprint_mb': 3500.0, 'metal_mb': 1200.0})


if __name__ == '__main__':
    unittest.main()
