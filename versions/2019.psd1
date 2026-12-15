# Settings for LabVIEW 2019.
# A new LabVIEW version needs a file like this one, named <year>.psd1.
@{
  # How LabVIEW is licensed:
  #   serial  activated with a serial number when the image is built (the image then contains the activation)
  #   server  a network licence server, configured when the container starts (not implemented yet)
  #   none    no licensing (for example LabVIEW 2026+ started with --headless for CI)
  Licensing = 'serial'

  # NI License Manager versions used to activate each product (serial licensing only).
  Activation = @{
    LabVIEW = '19.0001'
    RealTime = '19.0000'
    FPGA = '19.0000'
  }

  # Versions of the NI package feeds (https://download.ni.com/support/nipkg/products/...).
  Feeds = @{
    LabVIEW = '19.1'      # ni-labview-<year>(-x86)
    Modules = '19.0'      # ni-labview-<year>-<module>(-x86): RT, FPGA, VI Analyzer, ASPT, CD&Sim, MathScript
    SVToolkit = '19.0'    # ni-sv-toolkit-<year>(-x86)
    CompactRIO = '19.5'   # ni-compactrio
    VISA = '19.5'         # ni-visa
    DAQmx = '19.5'        # ni-daqmx
  }

  # ni-daqmx-runtime-core version installed by InstallDAQmxCore.ps1 (it must be in the DAQmx feed).
  DAQmxCoreVersion = '19.5.0.49152-0+f0'
}
