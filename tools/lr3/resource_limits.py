import json
import subprocess

for service, count, cpu, memory in [('app',3,500000000,268435456),('db',1,1000000000,536870912)]:
    ids = subprocess.check_output(['docker','compose','ps','-q',service],text=True).split()
    assert len(ids) == count, (service,len(ids))
    data = json.loads(subprocess.check_output(['docker','inspect',*ids],text=True))
    for container in data:
        actual = container['HostConfig']
        print(container['Name'], actual['NanoCpus'], actual['Memory'])
        assert actual['NanoCpus'] == cpu and actual['Memory'] == memory
print('LIMITS_PASS: all app replicas and db have the required limits')
