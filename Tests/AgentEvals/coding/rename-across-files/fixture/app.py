from users import get_usr


def greet(user_id):
    name = get_usr(user_id)
    return "hello " + name if name else "hello stranger"
