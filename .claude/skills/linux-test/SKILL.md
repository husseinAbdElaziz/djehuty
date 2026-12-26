---
name: linux-test
description: Run the Djehuty unit and end-to-end tests on Linux, in Docker, from the Mac. Use when asked to test on Linux, or after a change to shared or platform code (`src/platform.zig`) when the user wants both systems checked.
---

Run the same tests as the `test-linux` job in `.github/workflows/ci.yml`, inside the `djehuty-linux-test` Docker image.

## Steps

1. Check that the image is there:

   ```sh
   docker images -q djehuty-linux-test
   ```

   No output means it is gone. Build it again (about 2 minutes):

   ```sh
   docker build --load -t djehuty-linux-test .claude/skills/linux-test
   ```

2. Run the tests from the repo root:

   ```sh
   docker run --rm -v "$PWD":/src:ro djehuty-linux-test sh -c '
     mkdir /work && cd /src &&
     tar -c --exclude=.zig-cache --exclude=zig-out --exclude=dist --exclude=.git --exclude="CLAUDE-SECURITY-*" . | tar -x -C /work &&
     cd /work && zig build test --summary all && zig build e2e'
   ```

3. Report the unit test totals and the e2e result.

## Good to know

- The repo is mounted read-only and copied to `/work`. Zig writes its cache next to the code, so it must not build in the mount.
- Two skipped unit tests are normal on Linux. They are the Keychain tests.
- The Zig version in the `Dockerfile` here must match `minimum_zig_version` in `build.zig.zon`.
- Quick look without the image: `zig build -Dtarget=aarch64-linux-musl -p <scratch dir>` on the Mac gives one static program that runs in any Linux container.
