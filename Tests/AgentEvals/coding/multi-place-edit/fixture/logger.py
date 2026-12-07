"""Tiny logger."""


def startup():
    print("[log] starting up")
    print("[log] loading settings")
    print("-" * 20)

def database():
    print("[log] connecting to database")
    print("[log] database ready")
    print("db: ok")

def work():
    print("[log] processing job")
    print("[log] job finished")
    print("done")

def shutdown():
    print("[log] flushing cache")
    print("[log] shutting down")
    print("bye")


def run_all():
    startup()
    database()
    work()
    shutdown()
