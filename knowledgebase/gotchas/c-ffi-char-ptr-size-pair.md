# Xo `use c` Treats `(const char *, uint64_t)` as a Single `(ptr, len)` Slice Parameter

Status: Observed 2026-12-12 (`xo 0.60.0`)

## Symptom

Declaring `int64_t vhv_disk_create_sparse(const char *path, uint64_t size_bytes)` in a C header causes Xo's `use c` binder to collapse the two parameters into a single parameter, failing calls with:

```text
error XO0403: too many arguments to `vhv_disk_create_sparse`: it takes 1
```

## Cause

Xo's `use c` automatically pairs a `const char *` / `const unsigned char *` followed immediately by an integer size/length parameter into a single `Str`/`Bytes` slice parameter (passing pointer + length automatically).

## Fix / Workaround

When a C function takes a NUL-terminated `const char *path` AND an unrelated integer size/flags parameter, put the integer parameter **before** `const char *path` (e.g., `vhv_disk_create_sparse(uint64_t size_bytes, const char *path)`), or name the integer parameter so it isn't paired with the preceding pointer.
