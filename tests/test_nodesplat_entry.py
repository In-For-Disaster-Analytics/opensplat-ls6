import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

# Records every call; `pull [--force] <dest> <source>` writes a fake image at <dest>.
FAKE_APPTAINER = r'''#!/bin/bash
echo "$*" >> "$CALL_LOG"
if [[ "$1" == "pull" ]]; then
  echo "PULLENV cache=$APPTAINER_CACHEDIR tmp=$APPTAINER_TMPDIR" >> "$ENV_LOG"
  shift; while [[ "$1" == --* ]]; do shift; done
  printf 'fake-image' > "$1"
elif [[ "$1" == "exec" ]]; then
  env | grep '^APPTAINERENV_' | sed 's/=.*//' | sort >> "$ENV_LOG"
  env | grep -E '^APPTAINERENV_NODESPLAT_(IN_CONTAINER|IMAGE_REF|IMAGE_SHA256|PUBLIC_URL)=' | sort >> "$ENV_LOG"
fi
exit 0
'''


@unittest.skipUnless(shutil.which('sha256sum') and shutil.which('bash'), 'GNU coreutils required (Linux)')
class EntryScriptTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.tools = self.tmp / 'bin'
        self.tools.mkdir()
        self.write_tool('apptainer', FAKE_APPTAINER)
        self.job = self.tmp / 'job'
        self.inputs = self.tmp / 'in'
        self.outputs = self.tmp / 'out'
        for d in (self.job, self.inputs, self.outputs):
            d.mkdir()
        self.calls = self.tmp / 'calls'
        self.envlog = self.tmp / 'env'

    def write_tool(self, name, body):
        path = self.tools / name
        path.write_text(body)
        path.chmod(0o755)

    def run_entry(self, **extra):
        env = {'PATH': str(self.tools) + os.pathsep + os.environ['PATH'], 'CALL_LOG': str(self.calls),
               'ENV_LOG': str(self.envlog), '_tapisJobUUID': '44444444-4444-4444-8444-444444444444',
               '_tapisJobWorkingDir': str(self.job), 'NODESPLAT_PORT': '3101',
               'NODESPLAT_PUBLIC_URL': 'http://node.example:3101/', 'NODESPLAT_INPUT_ROOT': str(self.inputs),
               'NODESPLAT_OUTPUT_ROOT': str(self.outputs), 'NODESPLAT_API_CAPABILITY': 'a' * 43,
               'NODESPLAT_RUN_ID': '11111111-1111-4111-8111-111111111111',
               'NODESPLAT_SIF_CACHE_DIR': str(self.tmp / 'sifs'), 'HOME': str(self.tmp),
               # Must never reach the container:
               'TAPIS_ACCESS_TOKEN': 'eyJsecret.token.value', 'AWS_SECRET_ACCESS_KEY': 'hunter2'}
        env.update(extra)
        env = {k: v for k, v in env.items() if v is not None}   # None removes a default
        return subprocess.run(['bash', str(ROOT / 'nodesplat_entry.sh')], env=env, capture_output=True, text=True)

    def calls_text(self):
        return self.calls.read_text() if self.calls.exists() else ''

    def console_text(self):
        return (self.outputs / '11111111-1111-4111-8111-111111111111' / 'console.txt').read_text()

    def tap_env(self, ssh_body='echo "ssh $*" >> "$CALL_LOG"\nsleep 2\n',
                tap_body='tap_get_port() { echo 60123; }\n'):
        """A SLURM job on a TACC node: tap_functions hands out a login-node port, ssh builds the tunnel."""
        self.write_tool('ssh', '#!/bin/bash\n' + ssh_body)
        tap = self.tmp / 'tap_functions'
        tap.write_text(tap_body)
        return {'SLURM_JOB_ID': '3549051', 'NODESPLAT_TAP_FUNCTIONS': str(tap), 'NODESPLAT_PUBLIC_URL': None,
                'NODESPLAT_TUNNEL_SETTLE_SECONDS': '0'}

    def test_slurm_job_publishes_the_worker_through_a_tap_reverse_tunnel(self):
        result = self.run_entry(**self.tap_env())
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        # Both tunnels start in the background, so their log order is not fixed.
        tunnels = sorted(l for l in self.calls_text().splitlines() if l.startswith('ssh '))
        self.assertEqual(len(tunnels), 2)
        for line, login in zip(tunnels, ('login1', 'login2')):
            self.assertIn('-N -R 60123:', line)
            self.assertTrue(line.endswith(':3101 ' + login), line)
            self.assertIn('ExitOnForwardFailure=yes', line)
        self.assertIn('APPTAINERENV_NODESPLAT_PUBLIC_URL=http://ls6.tacc.utexas.edu:60123', self.envlog.read_text())
        console = self.console_text()
        self.assertIn('Tapis job 44444444-4444-4444-8444-444444444444 starting on', console)
        self.assertIn('worker published at http://ls6.tacc.utexas.edu:60123 through a TAP reverse tunnel', console)

    def test_a_failed_tunnel_is_retried_on_fresh_ports_then_stops_the_job_with_the_ssh_error(self):
        # The liveness check runs after the settle delay; give the failing fake ssh time to exit.
        env = self.tap_env(ssh_body='echo "Error: remote port forwarding failed for listen port $4" >&2\nexit 255\n')
        env['NODESPLAT_TUNNEL_SETTLE_SECONDS'] = '1'
        result = self.run_entry(**env)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('reverse tunnel to the login nodes failed', result.stderr)
        console = self.console_text()
        for attempt in (1, 2, 3):
            self.assertIn('reverse tunnel on login-node port 60123 failed (attempt %d of 3): Error: remote port '
                          'forwarding failed for listen port' % attempt, console)
        self.assertIn('ERROR: reverse tunnel to the login nodes failed after 3 attempts (see tunnel.log)', console)
        tunnel_log = (self.job / 'nodesplat-work' / 'tunnel.log').read_text()
        self.assertIn('--- attempt 3 of 3: login-node port 60123', tunnel_log)
        self.assertEqual(tunnel_log.count('remote port forwarding failed'), 6)   # two login nodes x three attempts
        self.assertNotIn('exec', self.calls_text())

    def test_a_port_already_bound_on_a_login_node_is_released_and_the_next_port_is_used(self):
        # tap_get_port hands out 60123 then 60124; ssh refuses the first (bound on a login node) and keeps the second.
        tap = ('tap_get_port() { n=$(cat "$CALL_LOG.ports" 2>/dev/null || echo 0); echo $((n + 1)) > "$CALL_LOG.ports"; '
               'echo $((60123 + n)); }\n'
               'tap_release_port() { echo "release $1" >> "$CALL_LOG"; }\n')
        ssh = ('echo "ssh $*" >> "$CALL_LOG"\n'
               'case "$*" in *" 60123:"*) echo "Error: remote port forwarding failed for listen port 60123" >&2; exit 255;; esac\n'
               'sleep 2\n')
        env = self.tap_env(ssh_body=ssh, tap_body=tap)
        env['NODESPLAT_TUNNEL_SETTLE_SECONDS'] = '1'
        result = self.run_entry(**env)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = self.calls_text()
        self.assertIn('release 60123', calls)
        self.assertNotIn('release 60124', calls)
        self.assertEqual(sum(1 for l in calls.splitlines() if l.startswith('ssh ') and ' 60124:' in l), 2)
        self.assertIn('APPTAINERENV_NODESPLAT_PUBLIC_URL=http://ls6.tacc.utexas.edu:60124', self.envlog.read_text())
        console = self.console_text()
        self.assertIn('reverse tunnel on login-node port 60123 failed (attempt 1 of 3): Error: remote port forwarding '
                      'failed for listen port 60123', console)
        self.assertIn('worker published at http://ls6.tacc.utexas.edu:60124 through a TAP reverse tunnel', console)

    def test_an_explicit_public_url_skips_the_tunnel(self):
        env = self.tap_env()
        env['NODESPLAT_PUBLIC_URL'] = 'http://node.example:3101/'
        self.assertEqual(self.run_entry(**env).returncode, 0)
        self.assertNotIn('ssh ', self.calls_text())
        self.assertIn('APPTAINERENV_NODESPLAT_PUBLIC_URL=http://node.example:3101/', self.envlog.read_text())

    def test_outside_slurm_the_node_address_is_advertised_directly(self):
        result = self.run_entry(NODESPLAT_PUBLIC_URL=None)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn('ssh ', self.calls_text())
        self.assertRegex(self.envlog.read_text(), r'APPTAINERENV_NODESPLAT_PUBLIC_URL=http://[^:\s]+:3101\n')
        self.assertIn('no TAP tunnel', self.console_text())

    def test_container_mode_pulls_once_then_runs_the_worker_in_the_image(self):
        result = self.run_entry()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        lines = self.calls_text().splitlines()
        self.assertEqual([l.split()[0] for l in lines], ['pull', 'exec'])
        self.assertIn('docker://ghcr.io/in-for-disaster-analytics/opensplat-ls6:nodesplat', lines[0])
        execute = lines[1]
        for expected in ('--nv', '--cleanenv', '--containall', '--no-home',
                         f'--bind {self.job}:{self.job}:rw', f'--bind {self.inputs}:{self.inputs}:ro',
                         f'--bind {self.outputs}:{self.outputs}:rw', '/opt/node/bin/node /opt/nodesplat/NodeSplat/index.js'):
            self.assertIn(expected, execute)
        # A second job reuses the cached image instead of pulling several GB again
        self.calls.write_text('')
        self.assertEqual(self.run_entry().returncode, 0)
        self.assertEqual([l.split()[0] for l in self.calls_text().splitlines()], ['exec'])

    def test_pull_progress_reaches_the_console_and_downloads_stay_off_home(self):
        self.assertEqual(self.run_entry().returncode, 0)
        console = (self.outputs / '11111111-1111-4111-8111-111111111111' / 'console.txt').read_text()
        self.assertIn('pulling the runtime image docker://ghcr.io/', console)
        self.assertIn('runtime image ready', console)
        self.assertIn('starting the worker in', console)
        # Apptainer's cache and temp space sit beside the SIF (scratch), never in $HOME
        pull = [l for l in self.envlog.read_text().splitlines() if l.startswith('PULLENV')][0]
        self.assertIn(f"cache={self.tmp}/sifs/.apptainer-cache", pull)
        self.assertIn(f"tmp=/tmp/nodesplat-apptainer-", pull)
        self.assertNotIn(str(self.tmp / '.apptainer'), pull)

    def test_a_failed_pull_is_reported_in_the_console_too(self):
        self.write_tool('apptainer', '#!/bin/bash\n[[ "$1" == pull ]] && exit 1\nexit 0\n')
        self.assertNotEqual(self.run_entry().returncode, 0)
        console = (self.outputs / '11111111-1111-4111-8111-111111111111' / 'console.txt').read_text()
        self.assertIn('ERROR: failed to pull', console)

    def test_console_path_is_only_used_for_a_valid_run_id(self):
        self.assertEqual(self.run_entry(NODESPLAT_RUN_ID='../../escape').returncode, 0)
        self.assertEqual([p for p in self.tmp.rglob('console.txt')], [])

    def test_only_the_intended_environment_crosses_into_the_container(self):
        self.assertEqual(self.run_entry().returncode, 0)
        env = self.envlog.read_text()
        for name in ('APPTAINERENV_NODESPLAT_API_CAPABILITY', 'APPTAINERENV_NODESPLAT_PORT',
                     'APPTAINERENV__tapisJobUUID', 'APPTAINERENV_NODESPLAT_TAPIS_JOB_ID'):
            self.assertIn(name, env)
        self.assertNotIn('TAPIS_ACCESS_TOKEN', env)
        self.assertNotIn('AWS_SECRET', env)
        self.assertIn('APPTAINERENV_NODESPLAT_IN_CONTAINER=1', env)
        self.assertIn('APPTAINERENV_NODESPLAT_IMAGE_REF=docker://ghcr.io/', env)
        sha = [l for l in env.splitlines() if l.startswith('APPTAINERENV_NODESPLAT_IMAGE_SHA256=')]
        self.assertEqual(len(sha), 1)
        self.assertRegex(sha[0].split('=', 1)[1], r'^[a-f0-9]{64}$')

    def test_refresh_repulls_a_moving_tag_but_never_a_digest_pin(self):
        self.assertEqual(self.run_entry().returncode, 0)
        self.calls.write_text('')
        self.assertEqual(self.run_entry(NODESPLAT_REFRESH_SIF='1').returncode, 0)
        self.assertEqual([l.split()[0] for l in self.calls_text().splitlines()], ['pull', 'exec'])
        pinned = 'docker://ghcr.io/org/img@sha256:' + 'b' * 64
        self.assertEqual(self.run_entry(NODESPLAT_IMAGE=pinned).returncode, 0)
        self.calls.write_text('')
        self.assertEqual(self.run_entry(NODESPLAT_IMAGE=pinned, NODESPLAT_REFRESH_SIF='1').returncode, 0)
        self.assertEqual([l.split()[0] for l in self.calls_text().splitlines()], ['exec'])

    def test_unsafe_image_references_and_modes_are_refused_before_apptainer_runs(self):
        for image in ('docker://x; rm -rf /', 'oras://ghcr.io/x', 'ghcr.io/x', 'docker://', 'docker://a b'):
            result = self.run_entry(NODESPLAT_IMAGE=image)
            self.assertNotEqual(result.returncode, 0, image)
        self.assertNotEqual(self.run_entry(NODESPLAT_RUN_MODE='bogus').returncode, 0)
        self.assertEqual(self.calls_text(), '')

    def test_failed_pull_is_a_failure_and_leaves_no_partial_image(self):
        self.write_tool('apptainer', '#!/bin/bash\n[[ "$1" == pull ]] && { printf partial > "${@: -2:1}"; exit 1; }\nexit 0\n')
        result = self.run_entry()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('failed to pull', result.stderr)
        self.assertEqual(list((self.tmp / 'sifs').glob('*.sif')), [])

    def test_host_mode_uses_the_given_node_binary_and_never_apptainer(self):
        self.write_tool('fake-node', '#!/bin/bash\necho "node $*" > "$CALL_LOG"\n')
        result = self.run_entry(NODESPLAT_RUN_MODE='host', NODESPLAT_NODE_BIN=str(self.tools / 'fake-node'))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(str(ROOT / 'NodeSplat' / 'index.js'), self.calls_text())
        self.assertNotIn('apptainer', self.calls_text())

    def test_host_mode_without_node_explains_both_remedies(self):
        result = self.run_entry(NODESPLAT_RUN_MODE='host', NODESPLAT_NODE_BIN='/nonexistent/node')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('NODESPLAT_NODE_BIN', result.stderr)
        self.assertIn('container', result.stderr)


if __name__ == '__main__':
    unittest.main()
