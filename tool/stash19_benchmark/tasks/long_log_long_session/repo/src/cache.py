DEFAULT_MAX_ENTRIES = 0


class LRUCache:
    def __init__(self, max_entries: int = DEFAULT_MAX_ENTRIES):
        if max_entries <= 0:
            raise ValueError("max_entries must be positive")
        self.max_entries = max_entries
        self._items = {}

    def put(self, key, value):
        if key in self._items:
            del self._items[key]
        elif len(self._items) >= self.max_entries:
            oldest = next(iter(self._items))
            del self._items[oldest]
        self._items[key] = value

    def get(self, key):
        if key not in self._items:
            return None
        value = self._items.pop(key)
        self._items[key] = value
        return value

    def __len__(self):
        return len(self._items)
