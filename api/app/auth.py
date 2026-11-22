"""API key check.

The service never stores raw keys. It holds a map from the SHA-256 hash of each
key to an opaque caller_id, e.g. {"3a7b...": "caller_9f2c41d0e8b1"}. A request's
X-API-Key is hashed and looked up; the caller_id comes only from that lookup,
never from the request body.

Where the map comes from:
  API_KEY_HASHES       the JSON map itself. On Cloud Run this environment variable
                       is filled from Secret Manager (secret ml-api-key-hashes).
  API_KEY_HASHES_FILE  path to a JSON file with the map, for local runs. Such files
                       end in .json and are ignored by git.

Keys are long random tokens (32 random bytes), so a plain SHA-256 is enough: there
is no dictionary of likely keys to try. Passwords chosen by people would need a
slow hash instead.
"""

import hashlib
import json
import os
import re

_HEX64 = re.compile(r"^[0-9a-f]{64}$")


def hash_key(raw_key):
    return hashlib.sha256(raw_key.encode("utf-8")).hexdigest()


class KeyStore:
    def __init__(self, hashes):
        bad = [h for h in hashes if not _HEX64.match(h)]
        if bad:
            raise ValueError(f"{len(bad)} entries are not 64-character lowercase SHA-256 hashes")
        self._hashes = dict(hashes)

    @classmethod
    def from_env(cls):
        if os.environ.get("API_KEY_HASHES"):
            return cls(json.loads(os.environ["API_KEY_HASHES"]))
        if os.environ.get("API_KEY_HASHES_FILE"):
            with open(os.environ["API_KEY_HASHES_FILE"]) as f:
                return cls(json.load(f))
        return cls({})  # no keys configured: every request is refused

    def __len__(self):
        return len(self._hashes)

    def caller_for(self, raw_key):
        """The caller_id for a key, or None if the key is missing or unknown."""
        if not raw_key:
            return None
        return self._hashes.get(hash_key(raw_key))
