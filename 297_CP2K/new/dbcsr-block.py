from easybuild.easyblocks.generic.cmakemake import CMakeMake
from easybuild.tools.build_log import EasyBuildError
from easybuild.tools.config import build_option
from easybuild.tools.modules import get_software_root


class EB_DBCSR(CMakeMake):
    """Support for building and installing DBCSR."""

    def configure_step(self):
        """Configure DBCSR with optional CUDA support."""

        if get_software_root('CUDA'):
            cuda_cc = build_option('cuda_compute_capabilities') or self.cfg['cuda_compute_capabilities']

            if not cuda_cc:
                raise EasyBuildError("CUDA compute capabilities must be specified for DBCSR")

            gpu_map = {
                '6.0': 'P100',
                '7.0': 'V100',
                '8.0': 'A100',
                '8.6': 'A100',
                '9.0': 'H100',
            }

            gpu_targets = set()

            for cc in cuda_cc:
                if cc not in gpu_map:
                    raise EasyBuildError("Unsupported CUDA compute capability for DBCSR: %s", cc)

                gpu_targets.add(gpu_map[cc])

            if len(gpu_targets) != 1:
                raise EasyBuildError(
                    "DBCSR supports only one GPU target per build, requested CUDA compute capabilities: %s",
                    cuda_cc,
                )

            gpu_target = gpu_targets.pop()

            self.log.info("Selected DBCSR GPU target %s for CUDA compute capabilities %s", gpu_target, cuda_cc)

            self.cfg.update('configopts', '-DUSE_ACCEL=cuda -DWITH_GPU=%s' % gpu_target)

        super().configure_step()
