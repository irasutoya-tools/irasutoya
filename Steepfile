# frozen_string_literal: true

target :lib do
  configure_code_diagnostics do |diagnostics|
    diagnostics[Steep::Diagnostic::Ruby::DifferentMethodParameterKind] = :error
    diagnostics[Steep::Diagnostic::Ruby::FalseAssertion] = :error
    diagnostics[Steep::Diagnostic::Ruby::IncompatibleAnnotation] = :error
    diagnostics[Steep::Diagnostic::Ruby::IncompatibleAssignment] = :error
    diagnostics[Steep::Diagnostic::Ruby::InsufficientTypeArgument] = :error
    diagnostics[Steep::Diagnostic::Ruby::MethodReturnTypeAnnotationMismatch] = :error
    diagnostics[Steep::Diagnostic::Ruby::RBSError] = :error
    diagnostics[Steep::Diagnostic::Ruby::TypeArgumentMismatchError] = :error
    diagnostics[Steep::Diagnostic::Ruby::UnannotatedEmptyCollection] = :error
    diagnostics[Steep::Diagnostic::Ruby::UnknownConstant] = :error
    diagnostics[Steep::Diagnostic::Ruby::UnsatisfiableConstraint] = :error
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
