"""Проверяет настоящие команды в изолированном chroot с подставными сетью и пакетным менеджером

Фикстуры проверяют отсутствие записи при тесте и границы установки пакетов, но не работу живого роутера
"""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

install = Path(sys.argv[1]).resolve()
source = Path('package/luci-app-podkop-config-auto-updater/root').resolve()
assert os.geteuid() == 0, 'Run isolated chroot tests with sudo'
checks = 0
chroot = shutil.which('chroot')
environment = {**os.environ, 'PATH': '/bin', 'LD_LIBRARY_PATH': str(install / 'lib')}

with tempfile.TemporaryDirectory(prefix='podkop-router-actions-') as directory:
    root = Path(directory)
    copied = set()

    def copy_binary(path, destination=None):
        path = Path(path)
        destination = destination or str(path)
        target = root / destination.lstrip('/')
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(path, target)
        if str(path) in copied:
            return
        copied.add(str(path))
        listing = subprocess.run(['ldd', str(path)], env={**os.environ, 'LD_LIBRARY_PATH': str(install / 'lib')},
                                 text=True, capture_output=True)
        assert 'not found' not in listing.stdout, listing.stdout
        for library in re.findall(r'(?:=>\s+|^\s*)(/[^\s]+)', listing.stdout, re.MULTILINE):
            copy_binary(library)

    shutil.copytree(install, root / str(install).lstrip('/'))
    for name in ['sh', 'mkdir', 'chmod', 'flock', 'mktemp', 'rm', 'cp', 'mv', 'sed', 'cat', 'sha256sum']:
        copy_binary(shutil.which(name), '/bin/' + name)
    copy_binary(install / 'bin/ucode', '/bin/ucode')
    for library in (install / 'lib').rglob('*.so*'):
        if library.is_file():
            copy_binary(library)
    (root / 'dev').mkdir()
    subprocess.run(['mknod', str(root / 'dev/null'), 'c', '1', '3'], check=True)
    os.chmod(root / 'dev/null', 0o666)

    def write(path, data, executable=False):
        target = root / path.lstrip('/')
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(data, encoding='utf-8')
        target.chmod(0o755 if executable else 0o600)

    write('/bin/ucode', f'#!/bin/sh\nexec "{install}/bin/ucode" -L "{install}/lib/ucode" "$@"\n', True)

    write('/bin/curl', '''#!/bin/sh
out=''
while [ "$#" -gt 0 ]; do
 case "$1" in --output|-o) shift; out="$1" ;; esac
 url="$1"; shift
done
[ "${MOCK_DOWNLOAD_FAIL:-0}" = 0 ] || exit 22
if [ "${MOCK_CURL_EXIT:-0}" != 0 ]; then printf '%s' "${MOCK_HTTP_CODE:-000}"; exit "$MOCK_CURL_EXIT"; fi
case "$url" in
 */releases/latest)
  printf '%s\\n' "$url" >> /fixtures/urls
  [ "$url" = "https://api.github.com/repos/$(cat /fixtures/repository)/releases/latest" ] || exit 99
  cp /fixtures/release.json "$out" ;;
 */releases/download/*)
  printf '%s\\n' "$url" >> /fixtures/urls
  case "$url" in "https://github.com/$(cat /fixtures/repository)/releases/download/"*) ;; *) exit 99 ;; esac
  case "${MOCK_ASSET_ERROR:-}" in
   once)
    if [ ! -f /fixtures/asset-retried ]; then
     : > /fixtures/asset-retried
     printf '000'
     exit 56
    fi ;;
   timeout) printf '000'; exit 28 ;;
   forbidden) printf '403'; exit 22 ;;
  esac
  cp "/fixtures/assets/${url##*/}" "$out" ;;
 https://raw.githubusercontent.com/*)
  printf '%s\\n' "$url" >> /fixtures/urls
  [ "$url" = "$(cat /fixtures/stock-url)" ] || exit 99
  cp /fixtures/stock-podkop "$out" ;;
 *) cp /fixtures/feed.json "$out" ;;
esac
printf '%s' "${MOCK_HTTP_CODE:-200}"
[ "${MOCK_HTTP_CODE:-200}" -lt 400 ] || exit 22
''', True)
    write('/bin/sleep', '#!/bin/sh\n[ "$1" = 2 ]\n', True)
    write('/bin/ubus', '''#!/bin/sh
[ "${MOCK_UBUS_FAIL:-0}" = 0 ] || exit 1
[ "$1 $2" = 'call service' ] && [ "$3" = list ] || exit 2
case "$4" in *sing-box*) name=sing-box ;; *podkop*) name=podkop ;; *) exit 2 ;; esac
active=false
if [ "$(cat /fixtures/service-running)" = 1 ]; then active=true; fi
printf '{"%s":{"instances":{"main":{"running":%s}}}}' "$name" "$active"
''', True)
    manager = '''#!/bin/sh
kind="${0##*/}"
action="$1"; shift
case "$action" in
 status|info)
  for arg do name="$arg"; done
  printf '%s\\n' "$name" >> /fixtures/version-queries
  [ -f "/fixtures/installed/$name" ] || exit 1
  value="$(cat "/fixtures/installed/$name")"
  if [ "$kind" = opkg ]; then printf 'Version: %s\\n' "$value";
  else printf '{\\n  "version": "%s"\\n}\\n' "$value"; fi ;;
 compare-versions)
  [ "${MOCK_COMPARE_FAIL:-0}" = 0 ] || exit 2
  if [ "$1" = "$3" ]; then comparison='='; elif [ "$3" = 9.9.9-r1 ] || [ "$3" = 0.261024.70000 ]; then comparison='<'; else comparison='>'; fi
  [ "$2" = "$comparison" ] ;;
 version)
  [ "${MOCK_COMPARE_FAIL:-0}" = 0 ] || exit 2
  if [ "$2" = "$3" ]; then printf '='; elif [ "$3" = 9.9.9-r1 ] || [ "$3" = 0.261024.70000 ]; then printf '<'; else printf '>'; fi ;;
 update)
  printf '%s update\\n' "$kind" >> /fixtures/calls
  [ "${MOCK_INDEX_FAIL:-0}" = 0 ] ;;
 install|add)
  printf '%s %s\\n' "$kind" "$action" >> /fixtures/calls
  [ "${MOCK_INSTALL_FAIL:-0}" = 0 ] || exit 1
  for file do
   [ "$file" = --allow-untrusted ] && continue
   name="$(sed -n '1p' "$file")"; value="$(sed -n '2p' "$file")"
   [ "${MOCK_VERSION_MISMATCH:-0}" = 0 ] || value=0.0.0-r1
   printf '%s' "$value" > "/fixtures/installed/$name"
   if [ "${MOCK_MISSING_TRANSLATION:-0}" = 1 ] && [ "$name" = luci-i18n-podkop-exp-ru ]; then rm "/fixtures/installed/$name"; fi
  done
  if [ "${MOCK_REPLACE_CODE:-0}" = 1 ]; then
   printf 'exit 99\\n' > /usr/libexec/podkop-config-auto-updater/software-io
   printf 'broken source\\n' > /usr/share/podkop-config-auto-updater/software.uc
  fi ;;
 *) exit 2 ;;
esac
'''
    write('/bin/opkg', manager, True)
    write('/bin/apk', manager, True)

    def reset(format='apk', token='demo_token', architecture='aarch64_cortex-a53'):
        for name in ['etc', 'tmp', 'fixtures']:
            shutil.rmtree(root / name, ignore_errors=True)
        shutil.copytree(source, root, dirs_exist_ok=True)
        release = "DISTRIB_RELEASE='" + ('25.12.6' if format == 'apk' else '24.10.7') + "'\n"
        if architecture is not None:
            release += "DISTRIB_ARCH='" + architecture + "'\n"
        write('/etc/openwrt_release', release)
        write('/etc/config/podkop_config_auto_updater', "config settings 'main'\n option enabled '0'\n option config_url 'https://github.com/example/config/blob/main/config/main.json'\n option github_token '" + token + "'\n")
        write('/etc/config/podkop', "config section 'main'\n option connection_type 'proxy'\n")
        write('/tmp/podkop-config-auto-updater/schedule.json', '{"next":1900000000}')
        write('/tmp/podkop-config-auto-updater/previous-podkop', 'previous configuration')
        write('/tmp/podkop-config-auto-updater/status.json', '{"state":"unchanged"}')
        write('/fixtures/feed.json', json.dumps({'schema_version': 2, 'revision': 'demo', 'main': {'user_domains': ['example.com']}, 'settings': {}}))
        write('/fixtures/calls', '')
        write('/fixtures/urls', '')
        (root / 'fixtures/installed').mkdir()
        return snapshot()

    def snapshot():
        paths = [root / 'etc/config/podkop', root / 'etc/config/podkop_config_auto_updater',
                 root / 'tmp/podkop-config-auto-updater/schedule.json', root / 'tmp/podkop-config-auto-updater/previous-podkop',
                 root / 'tmp/podkop-config-auto-updater/status.json']
        return {str(path): (path.read_bytes(), path.stat().st_mode) for path in paths}

    def command(program, action, extra=None):
        result = subprocess.run([chroot, str(root), '/usr/libexec/podkop-config-auto-updater/' + program, action],
                                env={**environment, **(extra or {})}, capture_output=True, text=True, timeout=20)
        assert 'demo_token' not in result.stdout + result.stderr
        assert result.stdout, (result.returncode, result.stderr)
        return result.returncode, json.loads(result.stdout)

    for case in ['valid', 'comments', 'unfinished_comment', 'network', 'json', 'schema', 'token', 'busy']:
        before = reset(token='' if case == 'token' else 'demo_token')
        write('/tmp/.uci/podkop', 'pending manual settings')
        if case == 'json': write('/fixtures/feed.json', '{broken JSON')
        if case == 'schema': write('/fixtures/feed.json', '{"schema_version":99}')
        if case == 'comments':
            write('/fixtures/feed.json', '// Группа\n' + (root / 'fixtures/feed.json').read_text() + '\n/* Конец */')
        if case == 'unfinished_comment': write('/fixtures/feed.json', '{/* unfinished')
        lock = None
        if case == 'busy':
            lock = (root / 'tmp/podkop-config-auto-updater/lock').open('w')
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        code, report = command('run', 'test', {'MOCK_DOWNLOAD_FAIL': '1' if case == 'network' else '0'})
        if lock: lock.close()
        valid = case in ['valid', 'comments']
        assert code == (0 if valid else 1), (case, report)
        assert report['state'] == ('tested' if valid else 'error'), (case, report)
        if case != 'busy':
            assert report['downloaded'] == (case in ['valid', 'comments', 'unfinished_comment', 'json', 'schema']), (case, report)
            assert report['parsed'] == (case in ['valid', 'comments', 'schema']), (case, report)
            assert report['valid'] == valid, (case, report)
        if case == 'unfinished_comment': assert report['error'] == 'invalid_json'
        assert snapshot() == before, case
        assert not list((root / 'tmp/podkop-config-auto-updater').glob('run.*'))
        checks += 1

    reset()
    write('/etc/init.d/podkop', '#!/bin/sh\nexit 0\n', True)
    updater = root / 'etc/config/podkop_config_auto_updater'
    updater.write_text(updater.read_text() + " list ignored_options 'main.user_domains'\n")
    before_podkop = (root / 'etc/config/podkop').read_bytes()
    code, report = command('run', 'update')
    assert code == 0 and report['state'] == 'unchanged', report
    assert (root / 'etc/config/podkop').read_bytes() == before_podkop
    metadata = json.loads((root / 'tmp/podkop-config-auto-updater/fields.json').read_text())
    assert metadata == {'fields': ['main.user_domains']}
    assert not (root / 'fixtures/version-queries').exists(), 'Legacy feeds must not query installed packages'
    checks += 1

    dns_feed = {'schema_version': 4, 'revision': 'dns-version-gate', 'main': {}, 'notUnderSanctions': {},
                'settings': {'dns_mode': 'order'}, 'sources': {}, 'members': {}, 'dns_servers': [
                    {'name': 'dns_google', 'type': 'doh', 'server': 'dns.google/dns-query'},
                    {'name': 'dns_provider', 'type': 'provider'}]}
    for manager_kind in ['opkg', 'apk']:
        for experimental, stable, succeeds in [('0.8.8-r1', '', False), ('', '0.7.24-r1', False),
                                               ('', '', False), ('0.8.9-r1', '0.7.24-r1', False),
                                               ('0.8.9-r1', '', True), ('0.9.0-r2', '', True)]:
            reset(manager_kind)
            write('/etc/init.d/podkop', '#!/bin/sh\nprintf "restart\\n" >> /fixtures/calls\n', True)
            write('/etc/config/podkop', "config settings 'settings'\n option config_version '2'\n"
                  "config section 'main'\nconfig dns_server 'dns_old'\n option type 'udp'\n option server '192.0.2.53'\n")
            write('/etc/config/podkop_config_auto_updater',
                  "config settings 'main'\n option enabled '0'\n option allow_deletes '1'\n"
                  " option config_url 'https://example.test/dns.json'\n")
            write('/fixtures/feed.json', json.dumps(dns_feed))
            if experimental: write('/fixtures/installed/podkop-exp', experimental)
            if stable: write('/fixtures/installed/podkop', stable)
            before_config = (root / 'etc/config/podkop').read_bytes()
            code, report = command('run', 'update')
            assert (root / 'fixtures/version-queries').read_text() == 'podkop-exp\npodkop\n'
            if succeeds:
                assert code == 0 and report['state'] == 'applied', (manager_kind, experimental, report)
                applied_config = (root / 'etc/config/podkop').read_text()
                assert "config dns_server 'dns_google'" in applied_config and "config dns_server 'dns_provider'" in applied_config
                assert 'dns_old' not in applied_config and "option dns_mode 'order'" in applied_config
                assert (root / 'fixtures/calls').read_text() == 'restart\n'
                code, repeated = command('run', 'update')
                assert code == 0 and repeated['state'] == 'unchanged', repeated
                assert (root / 'fixtures/calls').read_text() == 'restart\n'
            else:
                assert code == 1 and report['error'] == 'experimental_dns_version_required', (manager_kind, experimental, stable, report)
                assert (root / 'etc/config/podkop').read_bytes() == before_config
                assert not (root / 'fixtures/calls').read_text()
            checks += 1

    for with_ignored_dns in [False, True]:
        reset()
        write('/etc/init.d/podkop', '#!/bin/sh\nexit 0\n', True)
        write('/etc/config/podkop', "config settings 'settings'\n option config_version '2'\nconfig section 'main'\n")
        write('/etc/config/podkop_config_auto_updater', "config settings 'main'\n option happ_user_agent '0'\n option config_url 'https://example.test/dns.json'\n" +
              (" list ignored_options 'settings.dns_servers'\n list ignored_options 'settings.dns_mode'\n" if with_ignored_dns else ''))
        feed = dict(dns_feed)
        if not with_ignored_dns:
            del feed['dns_servers']
            feed['settings'] = {}
        write('/fixtures/feed.json', json.dumps(feed))
        before_config = (root / 'etc/config/podkop').read_bytes()
        code, report = command('run', 'update')
        assert code == 0 and report['state'] == 'unchanged', report
        assert (root / 'etc/config/podkop').read_bytes() == before_config
        assert not (root / 'fixtures/version-queries').exists(), 'Unselected new DNS settings must not query packages'
        checks += 1

    for version, happ, attach, expect_happ, expected_members in [
            ('0.8.24-r1', '1', '1', True, 2),
            ('0.8.20-r1', '1', '1', False, 2),
            ('0.8.24-r1', '0', '0', False, 0)]:
        reset()
        write('/etc/init.d/podkop', '#!/bin/sh\nexit 0\n', True)
        write('/etc/config/podkop', "config settings 'settings'\n option config_version '2'\n"
              "config section 'main'\nconfig section 'notUnderSanctions'\n"
              "config source 'local'\n option type 'subscription'\n option url 'https://example.test/sub'\n")
        write('/etc/config/podkop_config_auto_updater', "config settings 'main'\n option enabled '1'\n"
              " option config_url 'https://example.test/config'\n option happ_user_agent '" + happ + "'\n"
              " option auto_attach_sources '" + attach + "'\n")
        write('/fixtures/installed/podkop-exp', version)
        write('/fixtures/feed.json', json.dumps({'schema_version': 4, 'revision': 'auto-source-test',
              'main': {}, 'notUnderSanctions': {}, 'settings': {}, 'sources': {}, 'members': {}}))
        code, report = command('run', 'update')
        assert code == 0, (version, happ, attach, report)
        applied = (root / 'etc/config/podkop').read_text()
        assert ("option user_agent_preset 'happ'" in applied) == expect_happ
        assert applied.count('config member ') == expected_members
        code, report = command('run', 'update')
        assert code == 0 and report['state'] == 'unchanged', report
        checks += 1

    def wait_config():
        for attempt in range(200):
            code, report = command('run', 'status')
            if report.get('state') != 'running':
                return report
            time.sleep(0.05)
        raise AssertionError('Configuration update did not finish')

    for restart_fails in [False, True]:
        reset()
        write('/etc/init.d/podkop', '''#!/bin/sh
printf 'restart\\n' >> /fixtures/calls
ucode -e 'import { stat } from "fs"; while (!stat("/fixtures/continue")) sleep(20);'
exit ''' + ('1' if restart_fails else '0') + '\n', True)
        original = (root / 'etc/config/podkop').read_bytes()
        code, started = command('run', 'update-start')
        assert code == 0 and started['state'] == 'running' and started['operation'].startswith('run.'), started
        for attempt in range(200):
            code, report = command('run', 'status')
            if report.get('stage') == 'restarting':
                break
            time.sleep(0.05)
        assert report['state'] == 'running' and report['stage'] == 'restarting', report
        assert report['operation'] == started['operation']
        code, busy = command('run', 'update-start')
        assert code == 1 and busy == {'state': 'error', 'error': 'busy'}, busy
        code, during = command('run', 'status')
        assert during['state'] == 'running' and during['operation'] == started['operation'], during
        write('/fixtures/continue', '')
        finished = wait_config()
        assert finished['operation'] == started['operation'], finished
        if restart_fails:
            assert finished['state'] == 'error' and finished['error'] == 'rollback_restart_failed', finished
            assert (root / 'etc/config/podkop').read_bytes() == original
        else:
            assert finished['state'] == 'applied' and finished['revision'] == 'demo', finished
            assert finished['time'] >= during['time']
            assert 'example.com' in (root / 'etc/config/podkop').read_text()
            command('run', 'update-start')
            assert wait_config()['state'] == 'unchanged'
            assert (root / 'fixtures/calls').read_text() == 'restart\n'
        checks += 1

    reset()
    write('/tmp/podkop-config-auto-updater/status.json', '{"state":"running","stage":"restarting","operation":"run.interrupted"}')
    code, interrupted = command('run', 'status')
    assert code == 0 and interrupted['state'] == 'error' and interrupted['error'] == 'update_interrupted', interrupted
    assert interrupted['operation'] == 'run.interrupted'
    checks += 1

    reset()
    write('/etc/init.d/podkop', '#!/bin/sh\nexit 0\n', True)
    write('/tmp/.uci/podkop', 'pending manual settings')
    original = (root / 'etc/config/podkop').read_bytes()
    code, started = command('run', 'update-start')
    failed = wait_config()
    assert failed['state'] == 'error' and failed['error'] == 'pending_changes', failed
    assert failed['operation'] == started['operation']
    assert (root / 'etc/config/podkop').read_bytes() == original
    checks += 1

    for scenario in ['apply', 'deletes_disabled', 'target_disabled', 'invalid_comment']:
        reset()
        write('/etc/init.d/podkop', '#!/bin/sh\nprintf "restart\\n" >> /fixtures/calls\nexit 0\n', True)
        updater = root / 'etc/config/podkop_config_auto_updater'
        updater.write_text(updater.read_text() + " option allow_deletes '" + ('0' if scenario == 'deletes_disabled' else '1') + "'\n")
        if scenario == 'target_disabled':
            updater.write_text(updater.read_text() + " list ignored_options 'notUnderSanctions.user_domains'\n")
        write('/etc/config/podkop', "config settings 'settings'\n option dns_server '192.0.2.1'\nconfig section 'main'\n option connection_type 'proxy'\n option user_domain_list_type 'text'\n option user_domains_text 'ai.example'\nconfig section 'manual'\n option connection_type 'vpn'\n")
        title = 'AI services' if scenario != 'invalid_comment' else 'invalid\nheading'
        write('/fixtures/feed.json', json.dumps({
            'schema_version': 3, 'revision': 'split-worker-test',
            'main': {'user_domains': [{'value': 'ai.example', 'delete': True}, 'ordinary.example']},
            'notUnderSanctions': {
                'connection_type': 'proxy', 'proxy_config_type': 'urltest',
                'urltest_proxy_links': ['vless://synthetic@example.test:443'],
                'user_domains': [{'comment': title}, 'ai.example']
            }, 'settings': {}
        }))
        before_podkop = (root / 'etc/config/podkop').read_bytes()
        code, report = command('run', 'update')
        if scenario == 'apply':
            assert code == 0 and report['state'] == 'applied', report
            applied = (root / 'etc/config/podkop').read_text()
            assert applied.index("'notUnderSanctions'") < applied.index("'main'") < applied.index("'manual'")
            assert '// AI services\nai.example' in applied and 'ordinary.example' in applied
            assert "option dns_server '192.0.2.1'" in applied
            assert (root / 'fixtures/calls').read_text() == 'restart\n'
            code, repeated = command('run', 'update')
            assert code == 0 and repeated['state'] == 'unchanged', repeated
            assert (root / 'fixtures/calls').read_text() == 'restart\n'
            metadata = json.loads((root / 'tmp/podkop-config-auto-updater/fields.json').read_text())
            assert 'notUnderSanctions.user_domains' in metadata['fields']
            assert 'AI services' not in json.dumps(metadata)
        else:
            expected = 'invalid_comment' if scenario == 'invalid_comment' else 'section_move_blocked'
            assert code == 1 and report['error'] == expected, (scenario, report)
            assert (root / 'etc/config/podkop').read_bytes() == before_podkop
            assert not (root / 'fixtures/calls').read_text()
        checks += 1

    for curl_exit, http_code, expected in [
        (5, '000', 'download_proxy_dns_failed'), (6, '000', 'download_dns_failed'),
        (7, '000', 'download_connect_failed'), (28, '000', 'download_timeout'),
        (35, '000', 'download_tls_failed'), (51, '000', 'download_certificate_failed'),
        (60, '000', 'download_certificate_failed'), (77, '000', 'download_ca_failed'),
        (63, '200', 'download_too_large'), (47, '302', 'download_http_redirect'),
        (22, '401', 'download_http_unauthorized'), (22, '403', 'download_http_forbidden'),
        (22, '404', 'download_http_not_found'), (22, '429', 'download_http_rate_limited'),
        (22, '503', 'download_http_server_error'), (0, '302', 'download_http_redirect'),
        (0, '204', 'download_http_error'), (23, '000', 'download_failed')
    ]:
        before = reset()
        code, report = command('run', 'test', {'MOCK_CURL_EXIT': str(curl_exit), 'MOCK_HTTP_CODE': http_code})
        assert code == 1 and report['error'] == expected, (curl_exit, http_code, report)
        assert report['downloaded'] is False and report['parsed'] is False
        assert snapshot() == before
        assert not list((root / 'tmp/podkop-config-auto-updater').glob('run.*'))
        checks += 1

    def prepare_reset(variant='stable', format='apk', version=None):
        reset(format=format)
        version = version or ('0.8.8-r1' if variant == 'experimental' else '0.7.24-r1')
        package = 'podkop-exp' if variant == 'experimental' else 'podkop'
        write('/fixtures/installed/' + package, version)
        release = re.sub(r'-r\d+$', '', version.removeprefix('v'))
        repository = 'podkop-net/podkop-experimental' if variant == 'experimental' else 'itdoginfo/podkop'
        tag = ('v' if variant == 'experimental' else '') + release
        write('/fixtures/stock-url', f'https://raw.githubusercontent.com/{repository}/{tag}/podkop/files/etc/config/podkop')
        native = variant == 'experimental' and int(release.split('.')[2]) >= 8
        stock = ("config settings 'settings'\n option config_version '2'\nconfig source 'src1'\nconfig section 'main'\nconfig member\n option section 'main'\n option role 'server'\n option source 'src1'\n" if native else
                 "config settings 'settings'\n option dns_type 'udp'\nconfig section 'main'\n option connection_type 'proxy'\n option proxy_config_type 'url'\n option proxy_string ''\n")
        write('/fixtures/stock-podkop', stock)
        write('/etc/config/podkop', "config settings 'settings'\n option shutdown_correctly '0'\n option dns_server '192.0.2.8'\nconfig section 'main'\n option manual 'keep-before-stop'\nconfig section 'notUnderSanctions'\n option manual 'remove-at-reset'\n")
        write('/etc/config/network', 'LAN configuration remains')
        write('/etc/config/wireless', 'WiFi configuration remains')
        write('/fixtures/service-running', '1')
        write('/etc/init.d/sing-box', '#!/bin/sh\nexit 0\n', True)
        write('/etc/init.d/podkop', '''#!/bin/sh
case "$1" in
 stop)
  printf 'stop\\n' >> /fixtures/calls
  ucode -e 'import { readfile } from "fs"; if (index(readfile("/etc/config/podkop"), "keep-before-stop") < 0) exit(1);' || exit 9
  if [ "${MOCK_RESET_WAIT:-0}" = 1 ]; then
   ucode -e 'import { stat } from "fs"; while (!stat("/fixtures/continue")) sleep(20);'
  fi
  ucode -e 'import { cursor } from "uci"; let c=cursor(); c.set("podkop", "settings", "shutdown_correctly", "1"); c.commit("podkop");'
  printf '0' > /fixtures/service-running
  if [ "${MOCK_RESET_WRITE_FAIL:-0}" = 1 ]; then rm /etc/config/podkop.sattelite-new; fi
  if [ "${MOCK_RESET_CONCURRENT:-0}" = 1 ]; then
   ucode -e 'import { cursor } from "uci"; let c=cursor(); c.set("podkop", "main", "manual", "concurrent-change"); c.commit("podkop");'
  fi
  [ "${MOCK_RESET_STOP_FAIL:-0}" = 0 ] ;;
 start)
  printf 'start\\n' >> /fixtures/calls
  [ "${MOCK_RESET_START_FAIL:-0}" = 0 ] || exit 1
  printf '1' > /fixtures/service-running ;;
 *) exit 2 ;;
esac
''', True)
        protected = {name: (root / ('etc/config/' + name)).read_bytes() for name in ['podkop_config_auto_updater', 'network', 'wireless']}
        return (root / 'etc/config/podkop').read_bytes(), stock.encode(), protected

    for format in ['apk', 'ipk']:
        for variant in ['stable', 'experimental']:
            before, stock, protected = prepare_reset(variant, format)
            code, report = command('run', 'reset')
            assert code == 0 and report['state'] == 'reset' and report['action'] == 'reset' and report['service_stopped'] is True, report
            assert report['variant'] == variant
            assert (root / 'etc/config/podkop').read_bytes() == stock
            assert (root / 'tmp/podkop-config-auto-updater/previous-podkop').read_bytes() == before
            assert (root / 'fixtures/calls').read_text() == 'stop\n'
            assert (root / 'fixtures/service-running').read_text() == '0'
            assert (root / 'fixtures/urls').read_text().strip() == (root / 'fixtures/stock-url').read_text()
            assert all((root / ('etc/config/' + name)).read_bytes() == data for name, data in protected.items())
            checks += 1

    for scenario in ['pending', 'network', 'bad_stock', 'package_conflict', 'package_missing', 'old_version', 'state_fail', 'stop_fail', 'write_fail', 'concurrent', 'stopped_write_fail']:
        before, stock, protected = prepare_reset()
        extra = {}
        expected = {'pending': 'pending_changes', 'network': 'download_http_error', 'bad_stock': 'invalid_stock_config',
                    'package_conflict': 'podkop_variant_conflict', 'package_missing': 'podkop_package_missing',
                    'old_version': 'reset_unsupported_version', 'state_fail': 'reset_service_state_failed',
                    'stop_fail': 'reset_stop_failed', 'write_fail': 'write_failed', 'concurrent': 'reset_failed_manual_recovery',
                    'stopped_write_fail': 'write_failed'}[scenario]
        if scenario == 'pending': write('/tmp/.uci/podkop', 'unsaved manual config')
        if scenario == 'network': extra = {'MOCK_CURL_EXIT': '7', 'MOCK_HTTP_CODE': '000'}; expected = 'download_connect_failed'
        if scenario == 'bad_stock': write('/fixtures/stock-podkop', "config settings 'settings'\nconfig section 'main'\n option connection_type 'proxy'\n option proxy_config_type 'url'\n option proxy_string 'secret-server'\n")
        if scenario == 'package_conflict': write('/fixtures/installed/podkop-exp', '0.8.8-r1')
        if scenario == 'package_missing': (root / 'fixtures/installed/podkop').unlink()
        if scenario == 'old_version': write('/fixtures/installed/podkop', '0.6.1-r1')
        if scenario == 'state_fail': extra = {'MOCK_UBUS_FAIL': '1'}
        if scenario == 'stop_fail': extra = {'MOCK_RESET_STOP_FAIL': '1'}
        if scenario in ['write_fail', 'stopped_write_fail']: extra = {'MOCK_RESET_WRITE_FAIL': '1'}
        if scenario == 'stopped_write_fail': write('/fixtures/service-running', '0')
        if scenario == 'concurrent': extra = {'MOCK_RESET_CONCURRENT': '1'}
        code, report = command('run', 'reset', extra)
        assert code == 1 and report['state'] == 'error' and report['action'] == 'reset' and report['error'] == expected, (scenario, report)
        if scenario == 'concurrent':
            assert 'concurrent-change' in (root / 'etc/config/podkop').read_text()
            assert (root / 'fixtures/calls').read_text() == 'stop\n'
        else:
            assert (root / 'etc/config/podkop').read_bytes() == before, scenario
            calls = (root / 'fixtures/calls').read_text()
            assert calls == ('stop\nstart\n' if scenario in ['stop_fail', 'write_fail'] else 'stop\n' if scenario == 'stopped_write_fail' else ''), (scenario, calls)
        assert all((root / ('etc/config/' + name)).read_bytes() == data for name, data in protected.items())
        checks += 1

    before, stock, protected = prepare_reset('experimental')
    code, started = command('run', 'reset-start', {'MOCK_RESET_WAIT': '1'})
    assert code == 0 and started['state'] == 'running' and started['action'] == 'reset', started
    for attempt in range(200):
        code, report = command('run', 'status')
        if report.get('stage') == 'reset_stopping': break
        time.sleep(0.05)
    assert report['state'] == 'running' and report['action'] == 'reset' and report['operation'] == started['operation'], report
    code, busy = command('run', 'update-start')
    assert code == 1 and busy['error'] == 'busy', busy
    code, busy = command('software', 'self')
    assert code == 1 and busy['error'] == 'busy', busy
    write('/fixtures/continue', '')
    finished = wait_config()
    assert finished['state'] == 'reset' and finished['service_stopped'] is True and finished['operation'] == started['operation'], finished
    assert (root / 'etc/config/podkop').read_bytes() == stock
    assert all((root / ('etc/config/' + name)).read_bytes() == data for name, data in protected.items())
    checks += 1

    for manager_kind in ['opkg', 'apk']:
        for installed_stable, installed_experimental in [('0.7.24-r1', ''), ('', '0.8.9-r1'),
                                                          ('0.7.24-r1', '0.8.9-r1'), ('', ''),
                                                          ('0.7.24-r1', 'invalid-version')]:
            reset(manager_kind)
            write('/fixtures/installed/luci-app-podkop-config-auto-updater', '0.3.1-r1')
            if installed_stable: write('/fixtures/installed/podkop', installed_stable)
            if installed_experimental: write('/fixtures/installed/podkop-exp', installed_experimental)
            before = snapshot()
            (root / 'etc/config/podkop').unlink()
            write('/tmp/.uci/podkop', 'pending changes must not block version inventory')
            write('/tmp/podkop-config-auto-updater/software.json', '{"state":"error","target":"podkop","error":"podkop_missing"}')
            previous_status = (root / 'tmp/podkop-config-auto-updater/software.json').read_bytes()
            locks = [(root / ('tmp/podkop-config-auto-updater/' + name)).open('w') for name in ['software.lock', 'lock']]
            for lock in locks: fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            try:
                code, report = command('software', 'versions')
            finally:
                for lock in locks: lock.close()
            assert code == 0 and report['state'] == 'versions', (manager_kind, report)
            assert report['updater_version'] == '0.3.1-r1' and report['stable_version'] == (installed_stable or None), report
            if installed_experimental == 'invalid-version':
                assert report['experimental_version'] is None and report['errors'] == {'experimental': 'invalid_installed_version'}, report
            else:
                assert report['experimental_version'] == (installed_experimental or None) and report['errors'] == {}, report
            assert set(report) == {'state', 'updater_version', 'stable_version', 'experimental_version', 'errors'}
            assert not (root / 'etc/config/podkop').exists(), 'Inventory must not create missing Podkop config'
            assert not (root / 'etc/init.d/podkop').exists(), 'Inventory must not require or install the Podkop service'
            assert all(path.read_bytes() == data[0] for name, data in before.items()
                       if (path := Path(name)).name != 'podkop')
            assert (root / 'tmp/podkop-config-auto-updater/software.json').read_bytes() == previous_status
            assert (root / 'fixtures/calls').read_text() == '' and (root / 'fixtures/urls').read_text() == '', 'Inventory must not install or download'
            assert sorted((root / 'fixtures/version-queries').read_text().splitlines()) == [
                'luci-app-podkop-config-auto-updater', 'podkop', 'podkop-exp']
            assert not list((root / 'tmp/podkop-config-auto-updater').glob('versions.*'))
            checks += 1

    reset()
    code, report = command('software', 'versions')
    assert code == 0 and report == {'state': 'versions', 'updater_version': None, 'stable_version': None,
                                   'experimental_version': None, 'errors': {}}, report
    checks += 1

    reset()
    write('/etc/openwrt_release', "DISTRIB_RELEASE='23.05.5'\n")
    code, report = command('software', 'versions')
    assert code == 0 and report['errors'] == {name: 'package_query_failed' for name in ['updater', 'stable', 'experimental']}, report
    assert not (root / 'tmp/podkop-config-auto-updater/software.json').exists()
    checks += 1

    def prepare_release(target, format, current=None, variant='stable'):
        revision = '0.1.1' if target == 'self' else ('0.8.4' if variant == 'experimental' else '0.7.24')
        repository = 'hayOfLife/podkop-config-auto-updater' if target == 'self' else ('podkop-net/podkop-experimental' if variant == 'experimental' else 'itdoginfo/podkop')
        tag = 'v' + revision if target == 'self' or variant == 'experimental' else revision
        core = 'podkop-exp' if variant == 'experimental' else 'podkop'
        packages = ['luci-app-podkop-config-auto-updater'] if target == 'self' else [core, 'luci-app-' + core, 'luci-i18n-' + core + '-ru']
        write('/fixtures/repository', repository)
        assets = []
        for name in packages:
            old = current or ('0.1.0-r1' if target == 'self' else ('0.8.1-r1' if variant == 'experimental' else '0.7.23-r1'))
            if name == 'luci-i18n-podkop-exp-ru': old = '0.261024.70000'
            write('/fixtures/installed/' + name, old)
            expected = revision + '-r1'
            if target == 'self':
                filenames = [name + '-openwrt-' + ('25.12' if format == 'apk' else '24.10') + '.' + format]
            elif name == 'luci-i18n-' + core + '-ru':
                expected = revision
                filenames = [name + '-' + expected + '.' + format]
            else:
                expected = ('v' if format == 'ipk' else '') + expected
                suffixes = ['-x86-64', '-aarch64-cortex-a53'] if name == 'podkop-exp' else ['-all' if format == 'ipk' else '']
                filenames = [name + '-' + expected + suffix + '.' + format for suffix in suffixes]
            for filename in filenames:
                package_version = ('0.261025.79457' if format == 'ipk' else '0.261025.79453') if name == 'luci-i18n-podkop-exp-ru' else expected
                payload = name + '\n' + package_version + '\n'
                write('/fixtures/assets/' + filename, payload)
                assets.append({'name': filename, 'browser_download_url': f'https://github.com/{repository}/releases/download/{tag}/{filename}',
                               'digest': 'sha256:' + hashlib.sha256(payload.encode()).hexdigest(), 'size': len(payload)})
        release = {'tag_name': tag, 'draft': False, 'prerelease': False, 'assets': assets}
        write('/fixtures/release.json', json.dumps(release))
        return release

    def wait_result():
        for attempt in range(100):
            code, report = command('software', 'status')
            temporary = [path for path in (root / 'tmp/podkop-config-auto-updater').glob('software.*') if path.is_dir()]
            if report['state'] != 'running' and not temporary: return report
            time.sleep(0.05)
        raise AssertionError('Background update did not complete')

    for mode in ['once', 'timeout', 'forbidden']:
        before = reset()
        release = prepare_release('podkop', 'apk', variant='experimental')
        asset = next(item for item in release['assets'] if '-aarch64-cortex-a53.apk' in item['name'])
        command('software', 'podkop', {'MOCK_ASSET_ERROR': mode})
        report = wait_result()
        attempts = (root / 'fixtures/urls').read_text().splitlines().count(asset['browser_download_url'])
        if mode == 'once':
            assert report['state'] == 'updated' and attempts == 2, report
        else:
            expected = (28, 0, 3) if mode == 'timeout' else (22, 403, 1)
            assert report['state'] == 'error' and report['error'] == 'download_failed', report
            assert report['stage'] == 'downloading' and report['download_file'] == asset['name'], report
            assert (report['curl_exit'], report['http_status'], report['download_attempts']) == expected, report
            assert attempts == expected[2] and (root / 'fixtures/calls').read_text() == '', report
        assert snapshot() == before
        checks += 1

    for format, target in [('ipk', 'self'), ('apk', 'self'), ('ipk', 'podkop'), ('apk', 'podkop')]:
        before = reset(format)
        prepare_release(target, format)
        code, started = command('software', target, {'MOCK_REPLACE_CODE': '1' if target == 'self' else '0'})
        assert code == 0 and started['state'] == 'running'
        report = wait_result()
        assert report['state'] == 'updated', (format, target, report)
        assert report['installed_version'] == report['available_version']
        if target == 'podkop': assert report['variant'] == 'stable', report
        assert snapshot() == before
        assert (root / f'tmp/podkop-config-auto-updater/before-software-{target}/podkop').is_file()
        assert not list((root / 'tmp/podkop-config-auto-updater').glob('software.*??????'))
        checks += 1

    for format in ['ipk', 'apk']:
        for case in ['equal', 'newer', 'comparison_error']:
            before = reset(format)
            prepare_release('podkop', format)
            installed = ('v' if format == 'ipk' else '') + ('9.9.9-r1' if case == 'newer' else '0.7.24-r1')
            write('/fixtures/installed/podkop', installed)
            # Отсутствующий LuCI не должен запускать установку при актуальном ядре Podkop
            (root / 'fixtures/installed/luci-app-podkop').unlink()
            command('software', 'podkop', {'MOCK_COMPARE_FAIL': '1' if case == 'comparison_error' else '0'})
            report = wait_result()
            assert report['state'] == ('error' if case == 'comparison_error' else 'up_to_date'), (format, case, report)
            if case == 'comparison_error': assert report['error'] == 'package_compare_failed', report
            assert report['installed_version'] == installed
            assert report['available_version'] == ('v' if format == 'ipk' else '') + '0.7.24-r1'
            assert (root / 'fixtures/calls').read_text() == '', (format, case)
            assert snapshot() == before
            checks += 1

    for format in ['ipk', 'apk']:
        for architecture, russian in [('aarch64_cortex-a53', True), ('aarch64_cortex-a53', False), ('x86_64', True)]:
            before = reset(format, architecture=architecture)
            prepare_release('podkop', format, variant='experimental')
            # При обновлении старого ядра LuCI должен добавиться, даже если его раньше не было
            (root / 'fixtures/installed/luci-app-podkop-exp').unlink()
            if not russian: (root / 'fixtures/installed/luci-i18n-podkop-exp-ru').unlink()
            code, started = command('software', 'podkop')
            assert code == 0 and started['state'] == 'running', started
            report = wait_result()
            expected = ('v' if format == 'ipk' else '') + '0.8.4-r1'
            assert report['state'] == 'updated' and report['variant'] == 'experimental', (format, architecture, russian, report)
            assert report['installed_version'] == report['available_version'] == expected, report
            installed = {path.name: path.read_text() for path in (root / 'fixtures/installed').iterdir()}
            wanted = {'podkop-exp': expected, 'luci-app-podkop-exp': expected}
            if russian: wanted['luci-i18n-podkop-exp-ru'] = '0.261025.79457' if format == 'ipk' else '0.261025.79453'
            assert installed == wanted, (format, architecture, russian, installed)
            urls = (root / 'fixtures/urls').read_text().splitlines()
            assert urls[0] == 'https://api.github.com/repos/podkop-net/podkop-experimental/releases/latest', urls
            core_url = 'https://github.com/podkop-net/podkop-experimental/releases/download/v0.8.4/podkop-exp-' + expected + '-' + architecture.replace('_', '-') + '.' + format
            assert core_url in urls, urls
            assert len(urls) == (4 if russian else 3), urls
            assert all(url.startswith('https://github.com/podkop-net/podkop-experimental/releases/download/v0.8.4/') for url in urls[1:]), urls
            assert (root / 'fixtures/calls').read_text() == ('opkg update\nopkg install\n' if format == 'ipk' else 'apk update\napk add\n')
            assert snapshot() == before
            checks += 1

        for case in ['equal', 'newer', 'comparison_error']:
            before = reset(format)
            prepare_release('podkop', format, variant='experimental')
            installed = ('v' if format == 'ipk' else '') + ('9.9.9-r1' if case == 'newer' else '0.8.4-r1')
            write('/fixtures/installed/podkop-exp', installed)
            (root / 'fixtures/installed/luci-app-podkop-exp').unlink()
            command('software', 'podkop', {'MOCK_COMPARE_FAIL': '1' if case == 'comparison_error' else '0'})
            report = wait_result()
            assert report['state'] == ('error' if case == 'comparison_error' else 'up_to_date'), (format, case, report)
            if case == 'comparison_error': assert report['error'] == 'package_compare_failed', report
            assert report['variant'] == 'experimental' and report['installed_version'] == installed, report
            assert report['available_version'] == ('v' if format == 'ipk' else '') + '0.8.4-r1', report
            assert not (root / 'fixtures/installed/luci-app-podkop-exp').exists()
            assert (root / 'fixtures/installed/luci-i18n-podkop-exp-ru').read_text() == '0.261024.70000'
            assert (root / 'fixtures/calls').read_text() == ''
            assert (root / 'fixtures/urls').read_text().splitlines() == ['https://api.github.com/repos/podkop-net/podkop-experimental/releases/latest']
            assert snapshot() == before
            checks += 1

        for architecture in [None, '', 'all', 'noarch', 'bad/arch', 'AARCH64', 'a' * 65]:
            before = reset(format, architecture=architecture)
            prepare_release('podkop', format, variant='experimental')
            command('software', 'podkop')
            report = wait_result()
            assert report['state'] == 'error' and report['error'] == 'unsupported_architecture', (format, architecture, report)
            assert report['variant'] == 'experimental', report
            assert (root / 'fixtures/calls').read_text() == '' and (root / 'fixtures/urls').read_text() == ''
            assert snapshot() == before
            checks += 1

        for case, expected in [('wrong_arch', 'missing_package'), ('duplicate_asset', 'missing_package'),
                               ('malformed_release', 'invalid_release'), ('wrong_repository', 'invalid_package'),
                               ('checksum', 'checksum_mismatch'), ('translation_missing', 'installed_version_mismatch')]:
            before = reset(format)
            release = prepare_release('podkop', format, variant='experimental')
            asset = next(asset for asset in release['assets'] if '-aarch64-cortex-a53.' in asset['name'])
            if case == 'wrong_arch': release['assets'].remove(asset)
            if case == 'duplicate_asset': release['assets'].append(dict(asset))
            if case == 'malformed_release': release['assets'] = 'not an array'
            if case == 'wrong_repository': asset['browser_download_url'] = asset['browser_download_url'].replace('podkop-net/podkop-experimental', 'itdoginfo/podkop')
            if case == 'checksum':
                payload = (root / 'fixtures/assets' / asset['name']).read_text()
                write('/fixtures/assets/' + asset['name'], 'X' + payload[1:])
            write('/fixtures/release.json', json.dumps(release))
            command('software', 'podkop', {'MOCK_MISSING_TRANSLATION': '1' if case == 'translation_missing' else '0'})
            report = wait_result()
            assert report['state'] == 'error' and report['error'] == expected, (format, case, report)
            assert report['variant'] == 'experimental', report
            if case != 'translation_missing': assert (root / 'fixtures/calls').read_text() == '', (format, case)
            assert 'itdoginfo/podkop' not in (root / 'fixtures/urls').read_text()
            assert not (root / 'fixtures/installed/podkop').exists()
            assert snapshot() == before
            checks += 1

        for case, expected in [('missing', 'podkop_package_missing'), ('conflict', 'podkop_variant_conflict')]:
            before = reset(format)
            if case == 'conflict':
                prepare_release('podkop', format, variant='experimental')
                write('/fixtures/installed/podkop', '0.7.24-r1')
            installed = {path.name: path.read_bytes() for path in (root / 'fixtures/installed').iterdir()}
            command('software', 'podkop')
            report = wait_result()
            assert report['state'] == 'error' and report['error'] == expected, (format, case, report)
            assert (root / 'fixtures/calls').read_text() == '' and (root / 'fixtures/urls').read_text() == ''
            assert {path.name: path.read_bytes() for path in (root / 'fixtures/installed').iterdir()} == installed
            assert snapshot() == before
            checks += 1

    for case, expected in [('checksum', 'checksum_mismatch'), ('pending', 'pending_changes'), ('old', 'podkop_migration_required'),
                           ('install', 'package_install_failed'), ('version', 'installed_version_mismatch'),
                           ('unchanged', None), ('downgrade', None)]:
        before = reset()
        target = 'podkop' if case == 'old' else 'self'
        release = prepare_release(target, 'apk', '0.6.0-r1' if case == 'old' else ('0.1.1-r1' if case == 'unchanged' else ('9.9.9-r1' if case == 'downgrade' else None)))
        if case == 'checksum': write('/fixtures/assets/' + release['assets'][0]['name'], 'tampered')
        if case == 'pending': write('/tmp/.uci/podkop', 'pending change')
        command('software', target, {'MOCK_INSTALL_FAIL': '1' if case == 'install' else '0', 'MOCK_VERSION_MISMATCH': '1' if case == 'version' else '0'})
        report = wait_result()
        assert report['state'] == ('error' if expected else 'up_to_date'), (case, report)
        if expected: assert report['error'] == expected, (case, report)
        if case in ['checksum', 'pending', 'old', 'unchanged', 'downgrade']:
            assert (root / 'fixtures/calls').read_text() == '', case
        assert snapshot() == before, case
        checks += 1

print(f'Router actions: {checks} isolated download, parse, no-write and package-update scenarios passed')
