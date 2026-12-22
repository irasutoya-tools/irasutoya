# frozen_string_literal: true

target :lib do
  configure_code_diagnostics Steep::Diagnostic::Ruby.strict do |diagnostics|
    diagnostics[Steep::Diagnostic::Ruby::SyntaxError] = :error
    diagnostics[Steep::Diagnostic::Ruby::UnexpectedError] = :error

    # Dynamic callbacks and cleanup paths still rely on Steep's untyped inference.
    diagnostics[Steep::Diagnostic::Ruby::FallbackAny] = :hint
  end
  signature 'sig'
  library 'cgi'
  library 'date'
  library 'ipaddr'
  library 'json'
  library 'net-http'
  library 'open-uri'
  library 'openssl'
  library 'securerandom'
  library 'socket'
  library 'stringio'
  library 'tempfile'
  library 'tmpdir'
  library 'timeout'
  library 'zlib'
  check 'lib'
end
