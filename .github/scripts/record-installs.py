#!/usr/bin/env python3
"""يسجّل عدّاد تحميل النسخة اللي رايحة تتشال من المِرور العام، في ملف بالريبو الخاص.

بيتنده من الـ workflow قبل gh release upload --clobber.
لو أي قراءة فشلت: بيخرج بكود 0 من غير ما يكتب سطر — صفر كاذب أسوأ من فراغ.
"""
import base64
import datetime
import json
import os
import sys
import urllib.request

MIRROR = os.environ.get('MIRROR_REPO', '')
PRIVATE = os.environ.get('PRIVATE_REPO', '')
TAG = os.environ.get('TAG', 'latest')
TOKEN = os.environ.get('GH_TOKEN', '')
PATH = 'installs.jsonl'


def api(method, url, data=None):
    req = urllib.request.Request(
        url, method=method,
        data=json.dumps(data).encode() if data else None,
        headers={'Authorization': 'token ' + TOKEN,
                 'Accept': 'application/vnd.github+json',
                 'Content-Type': 'application/json'})
    with urllib.request.urlopen(req, timeout=30) as r:
        return json.load(r)


def main():
    if not (MIRROR and PRIVATE and TOKEN):
        print('ناقص إعداد — مفيش تسجيل')
        return 0
    try:
        rel = api('GET', f'https://api.github.com/repos/{MIRROR}/releases/tags/{TAG}')
        name = rel.get('name') or ''
        digits = [d for d in ''.join(c if c.isdigit() else ' ' for c in name).split()]
        if not digits:
            print('مفيش رقم بناء في اسم الريلز — مفيش تسجيل')
            return 0
        build = int(digits[-1])
        count = rel['assets'][0]['download_count']
    except Exception as e:
        print(f'قراءة العدّاد فشلت ({e}) — مفيش تسجيل')
        return 0

    url = f'https://api.github.com/repos/{PRIVATE}/contents/{PATH}'
    sha, body = None, ''
    try:
        cur = api('GET', url)
        sha = cur['sha']
        body = base64.b64decode(cur['content']).decode()
    except Exception:
        pass

    line = json.dumps({
        'build': build,
        'installs': int(count),
        'at': datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
    }) + '\n'
    data = {'message': f'installs for build {build}',
            'content': base64.b64encode((body + line).encode()).decode(),
            'branch': 'main'}
    if sha:
        data['sha'] = sha
    try:
        api('PUT', url, data)
        print('اتسجّل: ' + line.strip())
    except Exception as e:
        print(f'الكتابة فشلت ({e}) — مفيش سطر')
    return 0


if __name__ == '__main__':
    sys.exit(main())
