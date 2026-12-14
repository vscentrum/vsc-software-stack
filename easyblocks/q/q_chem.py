"""
EasyBuild support for installing Q-Chem from the offline installation package,
implemented as an easyblock
"""
import glob
import os

from easybuild.easyblocks.generic.binary import Binary
from easybuild.tools.build_log import EasyBuildError
from easybuild.tools.filetools import change_dir, mkdir, write_file
from easybuild.tools.run import run_shell_cmd


class EB_Q_minus_Chem(Binary):
    """Support for installing Q-Chem by running its interactive installer qcinstall.sh."""

    def install_step(self):
        """Run qcinstall.sh from the offline package, answering its questions."""
        installers = glob.glob(os.path.join(self.builddir, 'qc*', 'qcinstall.sh'))
        if len(installers) != 1:
            raise EasyBuildError("Expected exactly one qcinstall.sh in %s, found: %s", self.builddir, installers)
        change_dir(os.path.dirname(installers[0]))

        # an existing version.txt of the same major.minor version makes the installer skip
        # license registration, which would send registration data to q-chem.com
        write_file(os.path.join(self.installdir, 'version.txt'), self.version + '\n')
        # an existing shellvar.txt with QCSCRATCH and QCRSH skips the runtime environment questions;
        # QCSCRATCH is left empty as it is set per user by the module
        mkdir(os.path.join(self.installdir, 'config'))
        write_file(os.path.join(self.installdir, 'config', 'shellvar.txt'), "QCSCRATCH\nQCRSH ssh\n")

        qa = [
            (r"Please specify the path of the new Q-Chem (installation )?directory,\s+"
             r"(or type 'x' to exit|type 'x' to exit program, <Enter> to use \(/usr/local/qchem\))\s*>",
             self.installdir),
            # installdir is not empty because of the files written above
            (r"Press <Enter> or 'y' to confirm, 'n' to reselect, 'x' to exit\s*>", 'y'),
            (r"(?P<pkg>\d+) -- Linux 64-bit shared-memory version[^>]*"
             r"Please choose package to install or press 'x' to exit \[1-\d+\]\s*>", '%(pkg)s'),
            # keep default
            (r"Please specify a default value for MEM_TOTAL in megabytes \[\d+\]\s*>", ''),
        ]
        no_qa = [r"downloading and installing \S+ version \d+"]

        # unexpected questions make the installer wait for input: fail after the default qa_timeout
        run_shell_cmd("./qcinstall.sh --with-wget=nointernet", qa_patterns=qa, qa_wait_patterns=no_qa)
