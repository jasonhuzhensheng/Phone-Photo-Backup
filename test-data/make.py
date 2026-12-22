#!/usr/bin/python3
"""「AI照片备份」测试版专用假数据。只写 TEST_HOME 里面。"""
import json, os, plistlib, random, sys, time

home = os.environ.get("TEST_HOME", "").rstrip("/")
if not home.endswith("/Library/Application Support/AIAppTest/photobackup/home"):
    sys.exit("TEST_HOME 不是 photobackup 的测试家目录，退出")
random.seed(20261222)
LONG = "测试超长文字，用来看换行和截断。" * 40


def write(rel, data):
    p = os.path.join(home, rel)
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "wb") as f:
        f.write(data if isinstance(data, bytes) else data.encode("utf-8"))


def dump(rel, obj):
    write(rel, json.dumps(obj, ensure_ascii=False, indent=2))


import hashlib, shutil, struct, subprocess, zlib
HOME = home
DOMAIN = "io.github.jasonhuzhensheng.PhonePhotoBackup.test"   # 只写测试版的偏好域

def png(r, g, b, side=64):
    def chunk(t, d):
        return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xffffffff)
    raw = b"".join(b"\x00" + bytes((r, g, b)) * side for _ in range(side))
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", side, side, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")

def stamp(t):
    return time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime(t))

def manifest(name, files):
    dump("测试备份位置/%s/.phone-photo-backup.json" % name,
         {"schema_version": 1, "source_name": name, "updated_at": stamp(NOW), "files": files})

NOW = time.time()
for d in ("测试备份位置", "测试来源文件夹"):
    shutil.rmtree(os.path.join(HOME, d), ignore_errors=True)   # 只清测试家目录里上一次造的
total = 0
for name, count in (("测试手机 iPhone（备份）", 150), ("测试旧手机导出 " + LONG[:40], 30), ("测试空备份", 0)):
    files = {}
    for i in range(count):
        video = i % 10 == 9
        src = "DCIM/10%dAPPLE/TEST_%04d.%s" % (i // 100, i, "MOV" if video else "PNG")
        data = ("测试假视频（打不开，用来看缩略图失败）%s %d" % (name, i)).encode() if video else png(random.randrange(256), random.randrange(256), random.randrange(256))
        data = data if video else data + ("测试%s%d" % (name, i)).encode()
        if not (i % 37 == 5):            # 少数几条清单里有、文件丢了（出错状态）
            write("测试备份位置/%s/%s" % (name, src), data)
        when = stamp(NOW - (count - i) * 43200)
        files[src] = [{"sha256": hashlib.sha256(data).hexdigest(), "size_bytes": len(data), "backup_path": src,
                       "first_seen": when, "last_seen": when}]
        total += 1
    manifest(name, files)
write("测试备份位置/测试清单损坏/.phone-photo-backup.json", "{ 这是测试用的坏清单")
for i in range(40):
    write("测试来源文件夹/DCIM/100APPLE/TEST_NEW_%03d.PNG" % i, png(i * 6 % 256, 80, 160))
prefs = {"destinationPath": os.path.join(HOME, "测试备份位置"), "sourcePath": os.path.join(HOME, "测试来源文件夹"),
         "importToPhotos": False, "autoStartOnConnect": False, "reviewBeforeBackup": True,
         "referencePaths": []}
subprocess.run(["/usr/bin/defaults", "import", DOMAIN, "-"], input=plistlib.dumps(prefs), check=True)
print("假数据：备份清单里 %d 个文件，来源文件夹 40 张" % total)
