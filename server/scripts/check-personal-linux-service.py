"""Offline regression tests for the personal, single-GPU deployment profile."""
import runpy
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

MODULE = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'distribution/personal/linux-node.py'))
GPU = 'GPU-84543696-b916-452d-b6bc-5961cff4382b'


class DeploymentTests(unittest.TestCase):
    def test_private_address_and_stable_gpu_binding(self):
        config = MODULE['config']
        for address in ['0.0.0.0', '127.0.0.1', '8.8.8.8', '169.254.1.2', 'host', '::1']:
            with self.subTest(address=address), self.assertRaises(ValueError):
                config(address, 43138, GPU)
        for port in [0, 80, 65536]:
            with self.assertRaises(ValueError):
                config('192.168.1.2', port, GPU)
        with self.assertRaises(ValueError):
            config('192.168.1.2', 43138, '0')
        profile = config('192.168.1.2', 43138, GPU)
        self.assertEqual(profile['bind'], '192.168.1.2:43138')
        self.assertEqual(profile['nvidia']['uuid'], GPU)
        self.assertEqual(profile['nvidia']['min_free_mib'], 2048)

    def test_unreviewed_backend_and_symlink_are_rejected(self):
        with TemporaryDirectory() as folder:
            file = Path(folder) / 'node'
            file.write_bytes(b'')
            digest = MODULE['hashlib'].sha256(b'').hexdigest()
            verify = MODULE['verify']
            verify(file, digest)
            link = Path(folder) / 'other'
            link.symlink_to(file)
            with self.assertRaises(ValueError):
                verify(link, digest)
            file.write_bytes(b'changed')
            with self.assertRaises(ValueError):
                verify(file, digest)

    def test_service_starts_without_pairing_or_system_rights(self):
        unit = MODULE['SERVICE']
        self.assertIn('NoNewPrivileges=yes', unit)
        self.assertIn('Restart=on-failure', unit)
        self.assertIn('KillSignal=SIGINT', unit)
        self.assertNotIn('--pair', unit)
        self.assertNotIn('sudo', unit)


if __name__ == '__main__':
    unittest.main()
