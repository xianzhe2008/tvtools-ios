import hashlib, pathlib, plistlib, re, sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as z:
    names=z.namelist()
    if len(names)!=len(set(names)) or z.testzip(): raise ValueError("corrupt archive")
    roots=[n for n in names if re.fullmatch(r"Payload/[^/]+\.app/Info\.plist",n)]
    if roots!=["Payload/TVTools.app/Info.plist"]: raise ValueError("invalid payload")
    base=roots[0][:-10]
    info=plistlib.loads(z.read(roots[0]))
    project=pathlib.Path('project.yml').read_text()
    assert info['CFBundleShortVersionString']==re.search(r'MARKETING_VERSION: "([^"]+)"',project)[1]
    assert info['CFBundleVersion']==re.search(r'CURRENT_PROJECT_VERSION: "([^"]+)"',project)[1]
    assert info["CFBundleIdentifier"]=="com.example.tvtools"
    assert not info.get('UIFileSharingEnabled') and not info.get('LSSupportsOpeningDocumentsInPlace'), "Private Documents must not be exposed"
    exe=base+info["CFBundleExecutable"]
    if not z.getinfo(exe).external_attr >> 16 & 0o111: raise ValueError("executable mode")
    if not z.read(base+'AerialNotices.txt'): raise ValueError("licenses")
    pins=re.findall(r'^fetch (aerial-\w+) (\d+) ([0-9a-f]{64})$',pathlib.Path('Tools/embed-aerial.sh').read_text(),re.M)
    if len(pins)!=3: raise ValueError("missing pins")
    for name,n,digest in pins:
        data=z.read(base+name+'.apk')
        if len(data)!=int(n) or hashlib.sha256(data).hexdigest()!=digest: raise ValueError(name)
    print('IPA verified',info['CFBundleShortVersionString'],info['CFBundleVersion'])
