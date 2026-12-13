import json
import runpy
from pathlib import Path
from subprocess import run

gui = runpy.run_path('/usr/bin/happ-bridge')
gui['win'].show_all()
assert gui['port'].get_value_as_int() == 10808
base = Path('/usr/libexec/happ-bridge')
bridge = runpy.run_path(str(base / 'control'))
args = ('wlan0', '192.168.43.1', 10808)
assert gui['video'].get_active()
for active in (True, False):
    gui['video'].set_active(active)
    assert gui['command'](gui['stop']) == ['stop']
    assert gui['command'](gui['start']) == ['start' if active else 'start-full-udp', '10808']
    config = bridge['config'](*args, active)
    routes = json.loads(config)['route']['rules']
    assert routes[0]['action'] == 'hijack-dns'
    assert routes[-1]['server'] == 'proxy-dns'
    assert [r for r in routes if r['action'] == 'reject'] == (
        [dict(network='udp', port=443, action='reject', method='default')] if active else [])
    Path('/tmp/test.json').write_text(config)
    run([base / 'sing-box', 'check', '-c', '/tmp/test.json'], check=True)
rules = bridge['rules'](*args)
run(['nft', '-f', '-'], input=rules, text=True, check=True)
run(['nft', '-f', '-'], input='delete table inet happ_bridge\n' + rules, text=True, check=True)
run(['nft', 'delete', 'table', 'inet', 'happ_bridge'], check=True)
