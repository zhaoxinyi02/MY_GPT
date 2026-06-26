# -*- mode: python ; coding: utf-8 -*-


a = Analysis(
    ['app\\control_panel.py'],
    pathex=[],
    binaries=[],
    datas=[('src', 'runtime/src'), ('scripts', 'runtime/scripts'), ('node_modules', 'runtime/node_modules'), ('docs', 'runtime/docs'), ('package.json', 'runtime'), ('package-lock.json', 'runtime'), ('.env.example', 'runtime'), ('bin', 'runtime/bin'), ('app\\assets', 'assets')],
    hiddenimports=[],
    hookspath=[],
    hooksconfig={},
    runtime_hooks=[],
    excludes=[],
    noarchive=False,
    optimize=0,
)
pyz = PYZ(a.pure)

exe = EXE(
    pyz,
    a.scripts,
    a.binaries,
    a.datas,
    [],
    name='MYGPT-ControlPanel',
    debug=False,
    bootloader_ignore_signals=False,
    strip=False,
    upx=True,
    upx_exclude=[],
    runtime_tmpdir=None,
    console=False,
    disable_windowed_traceback=False,
    argv_emulation=False,
    target_arch=None,
    codesign_identity=None,
    entitlements_file=None,
    icon=['app\\assets\\mygpt.ico'],
)
