# Settings for LabVIEW 2021.
# A new LabVIEW version needs a file like this one, named <year>.psd1.
@{
  # How LabVIEW is licensed:
  #   serial  activated with a serial number when the image is built (the image then contains the activation)
  #   server  a network licence server, configured when the container starts (not implemented yet)
  #   none    no licensing (for example LabVIEW 2026+ started with --headless for CI)
  Licensing = 'serial'

  # NI License Manager versions used to activate each product (serial licensing only).
  Activation = @{
    LabVIEW = '21.0000'
    RealTime = '21.0000'
    FPGA = '21.0000'
  }

  # Versions of the NI package feeds (https://download.ni.com/support/nipkg/products/...).
  Feeds = @{
    LabVIEW = '21.0'      # ni-labview-<year>(-x86)
    Modules = '21.0'      # ni-labview-<year>-<module>(-x86): RT, FPGA, VI Analyzer, ASPT, CD&Sim, MathScript
    SVToolkit = '21.5'    # ni-sv-toolkit-<year>(-x86)
    CompactRIO = '21.0'   # ni-compactrio
    VISA = '21.0'         # ni-visa
    DAQmx = '21.0'        # ni-daqmx
  }

  # ni-daqmx-runtime-core version installed by InstallDAQmxCore.ps1 (it must be in the DAQmx feed).
  DAQmxCoreVersion = '21.0.0.49316-0+f164'
}
