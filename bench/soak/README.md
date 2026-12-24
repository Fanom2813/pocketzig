# Mixed traffic for some minutes

45 % lists of 30, 25 % one record, 10 % search, 10 % small hook, 5 % JSON hook, 5 % new records, from 256 connections with `wrk`.
The server has processors 0 to 2, `wrk` has processor 3. It is made for Linux with 4 processors.

1. Start PocketZig or PocketBase on port 18499 with `--dir seed` and a superuser `bench@example.com`, password `benchbench12`, run
   `python3 seed.py`, and stop it. This makes 1,000 posts. The login is only for the test.
2. For PocketBun: `bun add pocketbun@1.0.1` in this folder. For PocketBase: put its program here as `pocketbase`.
   Other places can be given in `POCKETZIG`, `POCKETBASE` and `BUN`.
3. `bash cmp.sh bun` or `bash cmp.sh pb`, then read `cmp.out`. `bash parts.sh` measures reading and saving apart, into `parts.out`.

Request logs are off in the test, for all servers: at this speed they would write about 1 GB each minute.
