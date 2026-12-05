# frozen_string_literal: true

target :lib do
  configure_code_diagnostics Steep::Diagnostic::Ruby.strict do |diagnostics|
    # Dynamic callbacks and cleanup paths still rely on Steep's untyped inference.
    diagnostics[Steep::Diagnostic::Ruby::FallbackAny] = :hint
    diagnostics[Steep::Diagnostic::Ruby::UnknownRecordKey] = :information
  end
  signature 'sig', 'spec/support'
  library 'cgi'
  library 'date'
  library 'ipaddr'
  library 'json'
  library 'net-http'
  library 'open-uri'
  library 'openssl'
  library 'socket'
  library 'stringio'
  library 'tempfile'
  library 'timeout'
  library 'zlib'
  check 'lib'
end
