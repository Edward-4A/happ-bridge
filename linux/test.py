import runpy
from pathlib import Path
from subprocess import run

gui = runpy.run_path('/usr/bin/happ-bridge')
gui['win'].show_all()
assert gui['port'].get_value_as_int() == 10808
base = Path('/usr/libexec/happ-bridge')
bridge = runpy.run_path(str(base / 'control'))
args = ('wlan0', '192.168.43.1', 10808)
Path('/tmp/test.json').write_text(bridge['config'](*args))
run([base / 'sing-box', 'check', '-c', '/tmp/test.json'], check=True)
rules = bridge['rules'](*args)
run(['nft', '-f', '-'], input=rules, text=True, check=True)
run(['nft', '-f', '-'], input='delete table inet happ_bridge\n' + rules, text=True, check=True)
run(['nft', 'delete', 'table', 'inet', 'happ_bridge'], check=True)
