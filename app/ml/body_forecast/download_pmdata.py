"""Downloads the parts of PMData that train.py uses into data/pmdata (git-ignored).

PMData: Thambawita et al., "PMData: a sports logging dataset", ACM MMSys 2020. Licence CC BY-NC 4.0 (non-commercial).
Original: https://datasets.simula.no/pmdata/ . Mirror used here (individual files, no 2 GB zip):
https://huggingface.co/datasets/aai530-group6/pmdata

Run: python -I download_pmdata.py
"""
import os
import urllib.request

BASE = 'https://huggingface.co/datasets/aai530-group6/pmdata/resolve/main/'
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'data', 'pmdata')
FILES = ['participant-overview.xlsx', 'license.txt', 'README.md'] + [f'p{i:02d}/googledocs/reporting.csv' for i in range(1, 17)]


def main():
    for rel in FILES:
        dest = os.path.join(OUT, rel.replace('googledocs/', ''))
        if os.path.exists(dest):
            continue
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        try:
            with urllib.request.urlopen(BASE + rel, timeout=60) as r, open(dest, 'wb') as f:
                f.write(r.read())
            print('ok  ', rel)
        except Exception as e:  # p15's reporting file is missing on the mirror; train.py skips it
            print('skip', rel, type(e).__name__)


if __name__ == '__main__':
    main()
