import sys; sys.path.insert(0, '/tmp/qc-live/bin')
from drive import *
name, label = sys.argv[1], sys.argv[2]
send(name, 'C-o'); time.sleep(3)
save(name, f'{label}-ctrl-o')
print('=== CTRL+O ==='); print('\n'.join(l for l in screen(name).splitlines() if l.strip()))
send(name, 'C-o'); time.sleep(2)
typeln(name, 'QC-PERM make a marker file')
wait_for(name, r'Do you want to proceed|Yes', 30); time.sleep(2)
save(name, f'{label}-permission')
print('=== PERMISSION ==='); print('\n'.join(l for l in screen(name).splitlines() if l.strip())[-2500:])
send(name, 'Escape'); time.sleep(4)
