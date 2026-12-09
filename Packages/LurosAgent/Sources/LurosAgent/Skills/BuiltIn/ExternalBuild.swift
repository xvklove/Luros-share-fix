extension BuiltInSkills {
    static let externalBuild = SkillDocument(
        name: "luros-external-build",
        description: "Building and installing a workspace (an imported repository) with its own tools: the build script Luros runs, what it gets, the one package it writes, and how that package is installed.",
        body: """
        # Building a workspace

        A workspace — an imported repository, or an empty project — keeps its
        own way of building. Luros runs one script of the project's and
        installs the one package it writes; it does not compile, sign or
        package for it.

        ## Declare the script
        In `luros-project.json` (Luros's file, which git ignores), beside
        what is already there:
        ```json
        "external": {"script": "luros/build.sh", "interpreter": "sh", "arguments": []}
        ```
        - `script`: a file in the project. Use the repository's own build
          script when it already does everything below; otherwise write a
          short one, such as `luros/build.sh`, that calls the repository's
          build.
        - `interpreter`: `sh` (the default), `bash`, `zsh`, `python3` or
          `perl`, the bootstrap's own. `arguments`: at most 32, optional.
        - Add no other member to `external`, and never change `projectID`,
          `kind` or `buildSystem`.

        ## What the script gets
        It runs as mobile in the project root, with no input, for at most 30
        minutes, and its output is the build log. Its environment:
        - the prepared toolchain first on `PATH`, with `SDKROOT` and
          `IPHONEOS_DEPLOYMENT_TARGET`, as shell_run has it: clang builds for
          iOS without `-isysroot`; pass `-arch`.
        - `LUROS_BUILD_ID`: the marker below.
        - `LUROS_BOOTSTRAP`: `roothide` or `rootless`, the package's target.
        - `LUROS_ARCHITECTURE`: the package's `Architecture`,
          `iphoneos-arm64e` for roothide, `iphoneos-arm64` for rootless.
        - `LUROS_PREFIX`: where package paths start, `/var/jb` for rootless
          and empty for roothide.
        - `LUROS_CONFIGURATION`: `debug` or `release`.
        - `LUROS_PROJECT_ROOT`: the project's real path.
        - `LUROS_PACKAGE_DIR`: an empty folder outside the project.

        Only the commands the environment section lists are there: no
        Apple `xcrun`, and usually no `make` or `python3`. A Mac build script
        is read and rewritten for what is here, never run as it is. The
        script runs in the bootstrap's shell, whose paths on roothide are not
        the compilers' (the luros-bootstrap-paths skill): give clang relative paths.

        ## Its first lines
        Every path the script removes, moves or writes is built from these
        variables, and an empty one turns it into `/`, which on roothide is
        the bootstrap's root. So the script stops before anything else when
        one is missing (a shell_run of it sets none of them):
        ```sh
        #!/bin/sh
        set -eu
        : "${LUROS_PACKAGE_DIR:?run this through luros_project_build}"
        : "${LUROS_PROJECT_ROOT:?}" "${LUROS_BOOTSTRAP:?}" "${LUROS_ARCHITECTURE:?}"
        : "${LUROS_BUILD_ID:?}" "${TMPDIR:?}"
        : "${LUROS_PREFIX?}" # set, and empty on roothide
        stage="$(mktemp -d "${TMPDIR:?}stage.XXXXXX")"
        trap 'rm -rf -- "${stage:?}"' EXIT
        ```
        Every later `rm`, `mv` or `cp` over a path with a variable in it
        spells it `${name:?}` too. Remove only inside `$stage` or
        `$LUROS_PACKAGE_DIR`, never under `$LUROS_PREFIX` alone (empty on
        roothide) or a path you built from a command's output without
        checking it.

        ## What the script does
        1. Compile with the toolchain: `arm64e` for roothide; `arm64` and
           `arm64e` for rootless, joined with `lipo`. Give clang paths
           relative to the project root. Define what a project build would
           (`-DLUROS_BOOTSTRAP_ROOTHIDE=1` or `-DLUROS_BOOTSTRAP_ROOTLESS=1`
           from `LUROS_BOOTSTRAP`, `-DLUROS_PACKAGE_ID=…`) when the code
           tests them, as the luros-bootstrap-paths helper does.
        2. Sign every Mach-O with `ldid -S` (`-S<entitlements.plist>` when it
           needs entitlements: a command-line tool takes the
           luros-device-executables skill's `Tool.entitlements`, whose IOKit
           classes the GPU and media frameworks need); unsigned code does not
           load, and the installer signs nothing for you.
        3. Lay the package out in a staging folder under the build's
           `TMPDIR`: a tweak's dylib at
           `$LUROS_PREFIX/Library/MobileSubstrate/DynamicLibraries/<Name>.dylib`
           with its filter `<Name>.plist` beside it, a tool under
           `$LUROS_PREFIX/usr/bin/`; and `DEBIAN/control` with the
           repository's Package, Version, Name, Author, Description and
           Depends, and `Architecture: $LUROS_ARCHITECTURE`. Add maintainer
           scripts only when the repository has them, with its own tokens
           already filled in. A link in the package is relative: on roothide
           an absolute target resolves against the system.
        4. Write exactly one `.deb` into `$LUROS_PACKAGE_DIR`, for example
           `dpkg-deb -b --root-owner-group "$stage" "$LUROS_PACKAGE_DIR/"`
           when the environment section lists dpkg-deb. Its own file name does
           not matter: Luros keeps the artifact under
           `<Package>-<Version>-<flavor>-arm64e.deb`, the name every build's
           package carries, renaming the file in the build's folder without
           touching its bytes. The `arm64e` there is a naming convention; the
           control file's `Architecture` must stay `$LUROS_ARCHITECTURE`.

        A tweak logs the marker `luros_package_confirm_loaded` looks for from its
        constructor: `LurosLoaded <LUROS_BUILD_ID>` with `os_log`, under a
        log whose subsystem is the package ID, as the tweak template does. Pass
        the ID in at compile time, such as
        `-DLUROS_BUILD_ID="\\"$LUROS_BUILD_ID\\""`.

        ## Then
        `luros_project_build` runs the script (in Strict mode it asks the user every time)
        and answers the package's artifact ID and digest; `luros_package_install`,
        `luros_package_confirm_loaded` and `luros_package_remove` work as the
        luros-packaging-and-install skill describes. The first install asks the
        user; it asks again only when the control file (but `Version`), a
        maintainer script or an installed path changes. A package someone
        installed on this device without Luros is never replaced: never
        rename the package to get past that, tell the user. Write how the
        project builds into `AGENTS.md` once it works.

        ## Distribution
        A workspace is distributed like any project: build
        `configuration: release` once per bootstrap, and the script builds
        for `LUROS_BOOTSTRAP` whatever this device runs. luros_project_check_distribution
        before it only says whether the script is declared; the release build
        checks the package it writes and lists, among its diagnostics, an
        identifier starting `local.luros.`, a version this project already
        packaged for that target, and a package other than the other
        target's latest release. Fix those in the script or the repository,
        never by renaming one target's package to pass as the other.
        """,
    )
}
