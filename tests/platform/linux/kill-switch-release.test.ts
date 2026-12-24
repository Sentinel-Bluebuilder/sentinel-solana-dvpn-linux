// ─── Restore network with a VPN service that does not answer: its own "kill-switch release" ───
// Runs the real script beside a stand-in for the service program; every call is written down in order.
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { describe, it, expect } from 'vitest';

/** knows: 'parent' = an older version that answers an unknown subcommand with the help of its parent and exit 0. */
function restore(o: { knows: boolean | 'parent'; releaseFails?: boolean; silent?: boolean; serviceDown?: boolean }): { calls: string[]; result: string; code: number | null } {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'ddv-ks-'));
  try {
    const bin = path.join(dir, 'bin');
    const calls = path.join(dir, 'calls');
    const program = path.join(dir, 'sentinel-dvpnd');
    fs.mkdirSync(bin);
    fs.writeFileSync(calls, '');
    const fake = (p: string, body: string): void => fs.writeFileSync(p, `#!/bin/bash\n${body}\n`, { mode: 0o755 });
    fake(program, `echo "program $*" >> '${calls}'
case "$*" in
  "kill-switch release --help") ${o.knows === true ? "printf 'remove the kill switch\\n\\nUsage:\\n  sentinel-dvpnd kill-switch release [flags]\\n'" : o.knows ? "printf 'Usage:\\n  sentinel-dvpnd kill-switch [command]\\n'" : 'exit 1'} ;;
  *) ${o.releaseFails ? "echo 'the DNS servers could not be put back' >&2; exit 1" : o.silent ? 'exit 0' : "echo 'kill switch released'"} ;;
esac`);
    fake(path.join(bin, 'systemctl'), `echo "systemctl $1" >> '${calls}'`);
    fake(path.join(bin, 'nft'), 'case "$1 $2" in "list table"|"delete table") exit 1 ;; esac; exit 0');
    fake(path.join(bin, 'ip'), 'case "$*" in *"link show dvpn"*|*"link show hy2"*|*"link show ovpn"*) exit 1 ;; esac; exit 0');
    fake(path.join(bin, 'pgrep'), 'exit 1');
    const real = fs.readFileSync('resources/scripts/remove-tunnels.sh', 'utf8');
    const script = real.replace('DVPND=/usr/local/lib/devnet-dvpn/sentinel-dvpnd', `DVPND='${program}'`);
    expect(script).not.toBe(real);
    fs.writeFileSync(path.join(dir, 'remove-tunnels.sh'), script);
    fs.copyFileSync('resources/scripts/_lib.sh', path.join(dir, '_lib.sh'));
    fs.mkdirSync(path.join(dir, 'devnet-dvpn-T3st'));
    const result = path.join(dir, 'devnet-dvpn-T3st', 'result.json');
    const r = spawnSync('bash', [path.join(dir, 'remove-tunnels.sh'), ...(o.serviceDown === false ? [] : ['--ServiceDown', '1']), '--Result', result], { env: { PATH: `${bin}:/usr/bin:/bin` }, encoding: 'utf8' });
    return { calls: fs.readFileSync(calls, 'utf8').trim().split('\n').filter(Boolean), result: fs.existsSync(result) ? fs.readFileSync(result, 'utf8') : '', code: r.status };
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

describe.skipIf(process.platform === 'win32')('remove-tunnels.sh: kill-switch release', () => {
  it('a version that knows it: stop the service, release, start it again', () => {
    const r = restore({ knows: true });
    expect(r.calls).toEqual(['program kill-switch release --help', 'systemctl stop', 'program kill-switch release --instance c0', 'systemctl start']);
    expect(r.code).toBe(0);
    expect(r.result).not.toContain('release failed');
  });
  it('a release that did not finish: its words are in the answer, and the service still starts again', () => {
    const r = restore({ knows: true, releaseFails: true });
    expect(r.result).toContain('kill switch release failed: the DNS servers could not be put back');
    expect(r.calls.at(-1)).toBe('systemctl start');
  });
  it('exit 0 without its own words is not a release', () => {
    expect(restore({ knows: true, silent: true }).result).toContain('kill switch release failed: it was not confirmed');
  });
  it('an older version that prints the help of the parent command with exit 0: never stopped, nothing released', () => {
    const r = restore({ knows: 'parent' });
    expect(r.calls).toEqual(['program kill-switch release --help']);
    expect(r.code).toBe(0);
  });
  it('an older version: asked once, never stopped', () => {
    expect(restore({ knows: false }).calls).toEqual(['program kill-switch release --help']);
  });
  it('the service answers (no --ServiceDown): neither asked nor stopped', () => {
    expect(restore({ knows: true, serviceDown: false }).calls).toEqual([]);
  });
});
