import sys

for i in range(1, 5001):
    if i == 1200:
        print("ERROR: disk quota exceeded in /var/cache/pkg")
    else:
        print("[%05d] compiling module artifact-%05d ... ok" % (i, i) + " " * 14)
sys.exit(1)
