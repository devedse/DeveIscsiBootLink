"""Check the exact bytes that an offline injector receives. Run in the Release artifact."""
import hashlib
import json
from pathlib import Path
import sys
import zipfile


def check(condition, message):
    if not condition:
        raise ValueError(message)


def sha(data):
    return hashlib.sha256(data).hexdigest().upper()


def verify(commit):
    manifest, = Path.cwd().glob('*-attestation-unsigned.json')
    metadata = json.loads(manifest.read_text())
    check(metadata['commit'] == commit, 'Wrong source commit')
    check(sha(Path(metadata['cab']).read_bytes()) == metadata['cabSha256'], 'Wrong CAB hash')
    path, = Path.cwd().glob('*-Lab.zip')
    with zipfile.ZipFile(path) as package:
        names = package.namelist()
        check(len(names) == len(set(n.lower() for n in names)), 'Duplicate path')
        for name in names:
            check(not name.startswith('/') and '\\' not in name and ':' not in name and
                  '..' not in name.split('/'), 'Invalid archive path')
            check(not name.lower().endswith(('.pfx', '.key', '.p12')), 'Unexpected key file')
        for name in ['README.md', 'docs/Lab.md', 'docs/Signing.md', 'docs/Driver.md',
                     'docs/DevePXEBoot.md', 'deploy/BootLink.ps1', 'deploy/Registration.ps1',
                     'deploy/Get-BootLinkProfile.ps1', 'deploy/Set-OfflineBootLink.ps1']:
            check(package.read(name), f'Missing {name}')
        record = json.loads(package.read('package.json'))
        check(record['version'] == metadata['version'] and record['signing'] == 'Lab' and
              record['name'] == 'DeveIscsiBootLink' and record['architecture'] == 'amd64', 'Unexpected metadata')
        thumbprint = hashlib.sha1(package.read('Lab.cer'), usedforsecurity=False).hexdigest().upper()
        check(record['signerThumbprint'] == thumbprint, 'Wrong disposable certificate')
        required = {'driver/DeveIscsiBootLink.' + ext for ext in ('inf', 'pdb', 'sys', 'cat')}
        check({f['path'] for f in record['files']} == required, 'Wrong package layout')
        for entry in record['files']:
            name = entry['path']
            check(sha(package.read(name)) == entry['sha256'], f'Mismatch for {name}')
        for submitted in metadata['files']:
            name = submitted['path']
            if name.endswith(('.inf', '.pdb')):
                check(sha(package.read('driver/' + Path(name).name)) == submitted['sha256'], name)
    print('Release manifest, file paths, hashes, symbols and certificate match.')


if __name__ == '__main__':
    verify(sys.argv[1])
