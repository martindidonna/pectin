import gzip
import hashlib
import json
from pathlib import Path
import tempfile
import unittest

import image


class Tests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.dir = Path(folder.name)

    def source(self, name, data):
        path = self.dir / name
        path.write_bytes(data)
        return str(path)

    def plan(self, entries):
        path = self.dir / "writes.json"
        path.write_text(json.dumps(entries))
        return path

    def test_image(self):
        # Out of order, with an offset into a larger source and gaps longer than one chunk.
        capacity = 3 * image.CHUNK + 1024
        big = bytes(range(256)) * 8
        entries = [dict(file=self.source("end", b"E" * 512), offset=capacity - 512, skip=0, length=512),
                   dict(file=self.source("big", big), offset=2048, skip=512, length=1024, sourceSize=2048),
                   dict(file=self.source("start", b"S" * 1024), offset=0, skip=0, length=1024)]
        out = self.dir / "a.img.gz"
        digest = image.save(self.plan(entries), capacity, out)
        expected = bytearray(capacity)
        expected[:1024] = b"S" * 1024
        expected[2048:3072] = big[512:1536]
        expected[-512:] = b"E" * 512
        self.assertEqual(gzip.decompress(out.read_bytes()), expected)
        self.assertEqual(digest, hashlib.sha256(out.read_bytes()).hexdigest())
        self.assertEqual((self.dir / "a.img.gz.sha256").read_text(), f"{digest}  a.img.gz\n")
        self.assertFalse((self.dir / "a.img.gz.part").exists())

    def test_bad_plans(self):
        file = self.source("a", bytes(1024))
        good = dict(file=file, offset=0, skip=0, length=1024)
        for entries in ([], [good, good | dict(offset=512)], [good | dict(offset=4096)], [good | dict(length=1000)],
                        [good | dict(length=512)], [good | dict(skip=512)], [good | dict(offset=-512)]):
            with self.assertRaises(ValueError):
                image.save(self.plan(entries), 4096, self.dir / "b.img.gz")
            self.assertFalse((self.dir / "b.img.gz").exists())

    def test_release(self):
        build, url, size, digest = image.release()
        self.assertEqual(build, "26B131")
        self.assertTrue(url.endswith("_26B131_Restore.ipsw"))
        self.assertEqual((size, len(digest)), (25_595_954_706, 64))


if __name__ == "__main__":
    unittest.main()
