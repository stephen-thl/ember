# VCS + Verdi + Design Compiler environment (tcsh). Edit the paths and the
# license server for your own installation, then: source env_vcs.cshrc
# (sim/vcs uses VCS + Verdi; syn/ uses Design Compiler.)

setenv VCS_HOME   <path-to-vcs>              # e.g. /opt/synopsys/vcs/<version>
setenv VERDI_HOME <path-to-verdi>            # e.g. /opt/synopsys/verdi/<version>
setenv SYN_HOME   <path-to-design-compiler>  # e.g. /opt/synopsys/syn/<version>

setenv PATH ${VCS_HOME}/bin:${VERDI_HOME}/bin:${SYN_HOME}/bin:${PATH}

# ASAP7 standard-cell .db libraries (asap7sc7p5t_22b_*_RVT_TT_170906.db), for syn/
setenv ASAP7_DB_DIR <path-to-asap7-db>       # e.g. <asap7libs>/db

setenv LM_LICENSE_FILE      <port>@<license-server>
setenv SNPSLMD_LICENSE_FILE <port>@<license-server>

# Verdi FSDB dumper (PLI) for VCS
if ($?LD_LIBRARY_PATH) then
    setenv LD_LIBRARY_PATH ${VERDI_HOME}/share/PLI/VCS/linux64:${LD_LIBRARY_PATH}
else
    setenv LD_LIBRARY_PATH ${VERDI_HOME}/share/PLI/VCS/linux64
endif
