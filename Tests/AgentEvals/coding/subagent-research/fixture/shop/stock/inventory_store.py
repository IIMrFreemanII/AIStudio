class Inventory:
    """Counts of every product we have on the shelf."""

    def __init__(self):
        self.counts = {}

    def add(self, sku, n=1):
        self.counts[sku] = self.counts.get(sku, 0) + n

    def available(self, sku):
        return self.counts.get(sku, 0)
