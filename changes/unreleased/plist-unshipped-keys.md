The iPhone app no longer declares Health write access or Bonjour browsing, which
1.0 doesn't use. The App Store build check now fails if either comes back, or if
the binary uses a required-reason API its privacy manifest doesn't declare.
