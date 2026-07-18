#!/usr/bin/env python3
# -*- coding: utf-8 -*-

# *****************************************************************************
# Copyright 2024 Autodesk, Inc. All rights reserved.
#
# SPDX-License-Identifier: Apache-2.0
#
# *****************************************************************************

import argparse
import glob
import os
import re
import pathlib
import shutil
import subprocess
import platform
import tempfile
import uuid

from utils import (
    download_file,
    extract_7z_archive,
    verify_7z_archive,
    update_env_path,
)
from make_python import get_python_interpreter_args

SOURCE_DIR = ""
OUTPUT_DIR = ""
TEMP_DIR = ""
VARIANT = ""

QT_OUTPUT_DIR = ""
PYTHON_OUTPUT_DIR = ""
OPENSSL_OUTPUT_DIR = ""

LIBCLANG_URL_BASE = "https://mirrors.ocf.berkeley.edu/qt/development_releases/prebuilt/libclang/libclang-release_"


def test_python_distribution(python_home: str) -> None:
    """
    Test the Python distribution.

    :param python_home: Package root of an Python package
    """
    tmp_dir = os.path.join(tempfile.gettempdir(), str(uuid.uuid4()))
    os.makedirs(tmp_dir)

    tmp_python_home = os.path.join(tmp_dir, os.path.basename(python_home))
    try:
        print(f"Moving {python_home} to {tmp_python_home}")
        shutil.move(python_home, tmp_python_home)

        # Validate the freshly-built PySide6 package by importing it.
        if os.environ.get("RV_PYSIDE_SKIP_WEBENGINE_CHECK") == "1":
            # "from PySide6 import *" eagerly imports EVERY module (PySide6.__all__),
            # including QtWebEngineCore, whose Qt6WebEngineCore.dll requires Media Foundation
            # -- a component absent on Windows Server Core build containers. Validate a
            # WebEngine-free core subset instead; the WebEngine binding (.pyd) is built and
            # works on a real Windows (the only build-time WebEngine import is this check).
            _validation_code = "from PySide6 import QtCore, QtGui, QtWidgets, QtNetwork, QtQml"
        else:
            _validation_code = "from PySide6 import *\nfrom PySide6 import QtWebEngineCore"
        python_validation_args = get_python_interpreter_args(tmp_python_home, VARIANT) + [
            "-c",
            _validation_code,
        ]
        print(f"Validating the PySide package with {python_validation_args}")
        subprocess.run(python_validation_args).check_returncode()
    finally:
        print(f"Moving {tmp_python_home} to {python_home}")
        shutil.move(tmp_python_home, python_home)


def prepare() -> None:
    """
    Run the clean step of the build. Removes everything.
    """
    if os.path.exists(TEMP_DIR) is False:
        os.makedirs(TEMP_DIR)

    # PySide6 requires Clang 13+.
    print("Setting up Clang...")
    clang_filename_suffix = ""
    fallback_clang_filename_suffix = None

    system = platform.system()
    if system == "Darwin":

        def get_clang_version():
            version_output = os.popen("clang --version").read()
            version_search = re.search(r"version (\d+)\.(\d+)\.(\d+)", version_output)
            if version_search:
                return version_search.groups()
            print("ERROR: Could not extract clang --version")
            return None

        def get_clang_filename_suffix(version):
            version_str = ".".join(version)
            return f"{version_str}-based-macos-universal.7z"

        def get_fallback_clang_filename_suffix(version):
            major_minor_version_str = ".".join(version[:2])
            if major_minor_version_str == "14.0":
                return "14.0.3-based-macos-universal.7z"
            elif major_minor_version_str == "15.0":
                return "15.0.0-based-macos-universal.7z"
            elif major_minor_version_str == "17.0":
                return "17.0.1-based-macos-universal.7z"
            return None

        clang_version = get_clang_version()
        if clang_version:
            clang_filename_suffix = get_clang_filename_suffix(clang_version)
            fallback_clang_filename_suffix = get_fallback_clang_filename_suffix(clang_version)

    elif system == "Linux":
        clang_filename_suffix = "19.1.0-based-linux-Rhel8.8-gcc10.3-x86_64.7z"
    elif system == "Windows":
        clang_filename_suffix = "19.1.0-based-windows-vs2019_64.7z"

    download_url = LIBCLANG_URL_BASE + clang_filename_suffix
    libclang_zip = os.path.join(TEMP_DIR, "libclang.7z")

    # if we have a failed download, clean it up and redownload.
    # checking for False since it can return None when archive doesn't have a CRC
    if os.path.exists(libclang_zip) and verify_7z_archive(libclang_zip) is False:
        os.remove(libclang_zip)

    # download it if necessary
    if os.path.exists(libclang_zip) is False:
        download_ok = download_file(download_url, libclang_zip)
        if not download_ok and fallback_clang_filename_suffix:
            fallback_download_url = LIBCLANG_URL_BASE + fallback_clang_filename_suffix
            print(f"WARNING: Could not download or version does not exist: {download_url}")
            print(f"WARNING: Attempting to fallback on known version: {fallback_download_url}...")
            download_ok = download_file(fallback_download_url, libclang_zip)
        if not download_ok:
            print(f"ERROR: Could not download or version does not exist: {download_url}")

    # clean up previous failed extraction
    libclang_tmp = os.path.join(TEMP_DIR, "libclang-tmp")
    if os.path.exists(libclang_tmp) is True:
        shutil.rmtree(libclang_tmp)

    # extract to a temp location and only move if successful
    libclang_extracted = os.path.join(TEMP_DIR, "libclang")
    if os.path.exists(libclang_extracted) is False:
        extract_7z_archive(libclang_zip, libclang_tmp)
        shutil.move(libclang_tmp, libclang_extracted)

    libclang_install_dir = os.path.join(libclang_extracted, "libclang")
    if OPENSSL_OUTPUT_DIR:
        os.environ["PATH"] = os.path.pathsep.join(
            [
                os.path.join(OPENSSL_OUTPUT_DIR, "bin"),
                os.environ.get("PATH", ""),
            ]
        )

    print(f"PATH={os.environ['PATH']}")

    os.environ["LLVM_INSTALL_DIR"] = libclang_install_dir
    os.environ["CLANG_INSTALL_DIR"] = libclang_install_dir

    # Note: numpy is now installed via requirements.txt in python3.cmake before PySide6 builds.

    cmakelist_path = os.path.join(SOURCE_DIR, "sources", "shiboken6", "ApiExtractor", "CMakeLists.txt")
    old_cmakelist_path = os.path.join(SOURCE_DIR, "sources", "shiboken6", "ApiExtractor", "CMakeLists.txt.old")
    if os.path.exists(old_cmakelist_path):
        os.remove(old_cmakelist_path)

    os.rename(cmakelist_path, old_cmakelist_path)
    with open(old_cmakelist_path) as old_cmakelist:
        with open(cmakelist_path, "w") as cmakelist:
            for line in old_cmakelist:
                new_line = line.replace(
                    " set(HAS_LIBXSLT 1)",
                    " #set(HAS_LIBXSLT 1)",
                )

                cmakelist.write(new_line)


def remove_broken_shortcuts(python_home: str) -> None:
    """
    Remove broken Python shortcuts that depend on the absolute
    location of the Python executable.

    Note that this method will also remove scripts like
    pip, easy_install and wheel that were left around by
    previous steps of the build pipeline.

    :param str python_home: Path to the Python folder.
    :param int version: Version of the python executable.
    """
    if platform.system() == "Windows":
        # All executables inside Scripts have a hardcoded
        # absolute path to the python, which can't be relied
        # upon, so remove all scripts.
        shutil.rmtree(os.path.join(python_home, "Scripts"))
    else:
        # Aside from the python executables, every other file
        # in the build is a script that does not support
        bin_dir = os.path.join(python_home, "bin")
        for filename in os.listdir(bin_dir):
            filepath = os.path.join(bin_dir, filename)
            if filename not in [
                "python",
                "python3",
                f"python{PYTHON_VERSION}",
            ]:
                print(f"Removing {filepath}...")
                os.remove(filepath)
            else:
                print(f"Keeping {filepath}...")


def build() -> None:
    """
    Run the build step of the build. It compile every target of the project.
    """
    python_home = PYTHON_OUTPUT_DIR
    python_interpreter_args = get_python_interpreter_args(python_home, VARIANT)

    pyside_build_args = python_interpreter_args + [
        os.path.join(SOURCE_DIR, "setup.py"),
        "install",
        f"--qtpaths={os.path.join(QT_OUTPUT_DIR, 'bin', 'qtpaths' + ('.exe' if platform.system() == 'Windows' else ''))}",
        "--ignore-git",
        "--standalone",
        "--verbose",
        "--verbose-build",
        "--log-level=verbose",
        f"--parallel={os.cpu_count() or 1}",
    ]

    if OPENSSL_OUTPUT_DIR:
        pyside_build_args.append(f"--openssl={os.path.join(OPENSSL_OUTPUT_DIR, 'bin')}")

    if platform.system() == "Windows":
        # Add Qt jom to the path to build in parallel
        jom_path = os.path.abspath(os.path.join(QT_OUTPUT_DIR, "..", "..", "Tools", "QtCreator", "bin", "jom"))
        if os.path.exists(os.path.join(jom_path, "jom.exe")):
            print(f"jom.exe was successfully located at: {jom_path}")
            update_env_path([jom_path])
        elif shutil.which("jom"):
            print("jom.exe found on PATH via shutil.which")
        else:
            print(f"Could not find jom.exe at the expected location: {jom_path}")
            print("Build performance might be impacted")

        # Add the debug switch to match build type but only on Windows
        # (on other platforms, PySide6 is built in release)
        if VARIANT == "Debug":
            pyside_build_args.append("--debug")

    # On Windows, build a clean subprocess environment. The parent shell is often
    # MSYS2 bash, which leaks Unix-style entries (e.g. "/c/Users/...") and
    # corrupted tokens into PATH. Those derail native Windows subprocesses that
    # look up cl.exe / nmake.exe / qtpaths.exe. We also set DISTUTILS_USE_SDK so
    # setuptools respects the already-initialized VC environment rather than
    # trying to locate vcvarsall.bat.
    build_env = os.environ.copy()
    if platform.system() == "Windows":
        build_env["DISTUTILS_USE_SDK"] = "1"
        build_env["MSSdk"] = "1"

        current_path = build_env.get("PATH", "")
        clean_entries = []
        seen = set()
        valid_entry = re.compile(r"^[A-Za-z]:[\\/]")
        for entry in current_path.split(os.pathsep):
            entry = entry.strip()
            if not entry:
                continue
            if not valid_entry.match(entry):
                continue
            if "'" in entry or '"' in entry or "->" in entry:
                continue
            key = entry.lower()
            if key in seen:
                continue
            seen.add(key)
            clean_entries.append(entry)
        build_env["PATH"] = os.pathsep.join(clean_entries)

        # Ensure MSVC tools and Windows SDK are visible to the subprocess.
        vs_base = os.environ.get("VSINSTALLDIR", "")
        if not vs_base:
            vswhere = os.path.join(
                os.environ.get("ProgramFiles(x86)", "C:\\Program Files (x86)"),
                "Microsoft Visual Studio", "Installer", "vswhere.exe",
            )
            if os.path.exists(vswhere):
                try:
                    vs_base = subprocess.check_output(
                        [vswhere, "-latest", "-prerelease", "-property", "installationPath", "-products", "*"],
                    ).decode().strip()
                except Exception:
                    pass
        if vs_base:
            vc_tools_base = os.path.join(vs_base, "VC", "Tools", "MSVC")
            if os.path.isdir(vc_tools_base):
                for msvc_ver in sorted(os.listdir(vc_tools_base), reverse=True):
                    vc_bin = os.path.join(vc_tools_base, msvc_ver, "bin", "HostX64", "x64")
                    vc_include = os.path.join(vc_tools_base, msvc_ver, "include")
                    vc_lib = os.path.join(vc_tools_base, msvc_ver, "lib", "x64")
                    if os.path.isfile(os.path.join(vc_bin, "cl.exe")):
                        print(f"Using MSVC {msvc_ver} from {vc_tools_base}")
                        build_env["PATH"] = vc_bin + os.pathsep + build_env.get("PATH", "")
                        existing_include = build_env.get("INCLUDE", "")
                        build_env["INCLUDE"] = vc_include + (";" + existing_include if existing_include else "")
                        existing_lib = build_env.get("LIB", "")
                        build_env["LIB"] = vc_lib + (";" + existing_lib if existing_lib else "")
                        # Windows 10 SDK
                        win_sdk_root = os.environ.get("WindowsSdkDir", r"C:\Program Files (x86)\Windows Kits\10")
                        win_sdk_ver = os.environ.get("WindowsSDKVersion", "").rstrip("\\")
                        if not win_sdk_ver:
                            sdk_inc = os.path.join(win_sdk_root, "Include")
                            if os.path.isdir(sdk_inc):
                                for sv in sorted(os.listdir(sdk_inc), reverse=True):
                                    if os.path.isdir(os.path.join(sdk_inc, sv, "ucrt")):
                                        win_sdk_ver = sv
                                        break
                        if win_sdk_ver:
                            sdk_inc_ucrt = os.path.join(win_sdk_root, "Include", win_sdk_ver, "ucrt")
                            sdk_inc_um = os.path.join(win_sdk_root, "Include", win_sdk_ver, "um")
                            sdk_inc_shared = os.path.join(win_sdk_root, "Include", win_sdk_ver, "shared")
                            sdk_lib_ucrt = os.path.join(win_sdk_root, "Lib", win_sdk_ver, "ucrt", "x64")
                            sdk_lib_um = os.path.join(win_sdk_root, "Lib", win_sdk_ver, "um", "x64")
                            sdk_bin = os.path.join(win_sdk_root, "bin", win_sdk_ver, "x64")
                            build_env["INCLUDE"] += ";" + ";".join([sdk_inc_ucrt, sdk_inc_um, sdk_inc_shared])
                            build_env["LIB"] += ";" + ";".join([sdk_lib_ucrt, sdk_lib_um])
                            build_env["PATH"] = sdk_bin + os.pathsep + build_env["PATH"]
                        break

    print(f"Executing {pyside_build_args}")
    subprocess.run(pyside_build_args, env=build_env).check_returncode()

    generator_cleanup_args = python_interpreter_args + [
        "-m",
        "pip",
        "uninstall",
        "-y",
        "shiboken6_generator",
    ]

    print(f"Executing {generator_cleanup_args}")
    subprocess.run(generator_cleanup_args).check_returncode()

    # Even if we remove shiboken6_generator from pip, the files stays... for some reasons
    generator_cleanup_args = python_interpreter_args + [
        "-c",
        "\n".join(
            [
                "import os, shutil",
                "try:",
                "  import shiboken6_generator",
                "except:",
                "  exit(0)",
                "shutil.rmtree(os.path.dirname(shiboken6_generator.__file__))",
            ]
        ),
    ]

    print(f"Executing {generator_cleanup_args}")
    subprocess.run(generator_cleanup_args).check_returncode()

    if OPENSSL_OUTPUT_DIR and platform.system() == "Windows":
        pyside_folder = glob.glob(os.path.join(python_home, "**", "site-packages", "PySide6"), recursive=True)[0]
        openssl_libs = glob.glob(os.path.join(OPENSSL_OUTPUT_DIR, "bin", "lib*"))

        for lib in openssl_libs:
            print(f"Copying {lib} into {pyside_folder}")
            shutil.copy(lib, pyside_folder)

    remove_broken_shortcuts(python_home)
    test_python_distribution(python_home)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()

    parser.add_argument("--prepare", dest="prepare", action="store_true")
    parser.add_argument("--build", dest="build", action="store_true")

    parser.add_argument("--source-dir", dest="source", type=pathlib.Path, required=True)
    parser.add_argument("--python-dir", dest="python", type=pathlib.Path, required=True)
    parser.add_argument("--qt-dir", dest="qt", type=pathlib.Path, required=True)
    parser.add_argument("--openssl-dir", dest="openssl", type=pathlib.Path, required=False)
    parser.add_argument("--temp-dir", dest="temp", type=pathlib.Path, required=True)
    parser.add_argument("--output-dir", dest="output", type=pathlib.Path, required=True)

    parser.add_argument("--variant", dest="variant", type=str, required=True)

    # Major and minor version with dots.
    parser.add_argument("--python-version", dest="python_version", type=str, required=True, default="")

    parser.set_defaults(prepare=False, build=False)

    args = parser.parse_args()

    SOURCE_DIR = args.source
    OUTPUT_DIR = args.output
    TEMP_DIR = args.temp
    OPENSSL_OUTPUT_DIR = args.openssl
    PYTHON_OUTPUT_DIR = args.python
    QT_OUTPUT_DIR = args.qt
    VARIANT = args.variant
    PYTHON_VERSION = args.python_version
    print(args)

    if args.prepare:
        prepare()

    if args.build:
        build()
