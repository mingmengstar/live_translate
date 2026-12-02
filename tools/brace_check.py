import re

files = [
    'android/app/src/main/kotlin/com/example/live_translate/MainActivity.kt',
    'packages/flutter_screen_overlay/android/src/main/java/flutter/overlay/window/flutter_overlay_window/OverlayService.java',
]

for f in files:
    s = open(f).read()
    # 去掉块注释
    s = re.sub(r'/\*[\s\S]*?\*/', '', s)
    # 去掉行注释
    out = []
    for line in s.split('\n'):
        idx = line.find('//')
        out.append(line if idx == -1 else line[:idx])
    s = '\n'.join(out)
    # 去掉字符串字面量
    s = re.sub(r'"(?:\\.|[^"\\])*"', '""', s)
    s = re.sub(r"'(?:\\.|[^'\\])*'", "''", s)
    depth = s.count('{') - s.count('}')
    paren = s.count('(') - s.count(')')
    print(f"{f.split('/')[-1]}: brace={depth} paren={paren}")
