from users import get_usr


def message(user_id, text):
    who = get_usr(user_id) or "nobody"
    return "[%s] %s" % (who, text)
