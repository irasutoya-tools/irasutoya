# frozen_string_literal: true

target :lib do
  configure_code_diagnostics do |diagnostics|
    diagnostics[Steep::Diagnostic::Ruby::IncompatibleAssignment] = :error
    diagnostics[Steep::Diagnostic::Ruby::RBSError] = :error
    diagnostics[Steep::Diagnostic::Ruby::UnknownConstant] = :error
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
