# automated-utility-testing Specification

## Purpose
Describe the test directory, execution conventions and verification of AutoHotkey utilities.
## Requirements
### Requirement: Standardized Test Directory
The project SHALL maintain a dedicated `tests/` directory at the repository root for all automated and semi-automated verification scripts.

#### Scenario: Location of new library tests
- **WHEN** a developer creates a new verification script for a library component
- **THEN** the script SHALL be placed in the `tests/` folder to ensure visibility and separation from production code

### Requirement: Test Naming Convention
Verification scripts SHALL follow the naming pattern `test_<ComponentName>.ahk` to ensure consistency with existing test suites and facilitate discovery.

#### Scenario: Naming a test for ClipboardUtil
- **WHEN** naming a test for `ClipboardUtil.ahk`
- **THEN** the file name SHALL be `test_ClipboardUtil.ahk`

### Requirement: Hardening Suite Execution in Unified AutoHotkey Test Runner
`run_tests.py` SHALL execute `kardenwort-window\tests\test_phase4_hardening.ahk` alongside `tests\test_ClipboardUtil.ahk`, `kardenwort-window\tests\test_fsm_headless.ahk`, and `kardenwort-window\tests\test_kardenwort_window.ahk`, failing with non-zero exit code if any assertion fails, and `.gitignore` SHALL exclude `kardenwort-window/tests/phase4_test_results.txt` so running tests leaves the repository clean.

#### Scenario: Unified runner executes hardening suite and keeps working tree clean
- **WHEN** `python run_tests.py` runs inside `U:\voothi\20240411110510-autohotkey`
- **THEN** `kardenwort-window\tests\test_phase4_hardening.ahk` is executed and reported in stdout
- **AND** `git status --short` remains clean after the run

### Requirement: Python Bytecode Clean-Worktree Exclusion
`.gitignore` in `U:\voothi\20240411110510-autohotkey` SHALL exclude `__pycache__/` and `*.pyc` alongside `kardenwort-window/tests/phase4_test_results.txt` so running `run_tests.py` or Python syntax checks never dirties the repository worktree prior to `multi-repo-sync sync`.

#### Scenario: Python test runner execution leaves git status clean
- **WHEN** `python run_tests.py` or `python -m py_compile run_tests.py` executes inside `U:\voothi\20240411110510-autohotkey`
- **THEN** any generated `__pycache__/` or `*.pyc` artifacts are ignored by git and `git status --short` remains empty

