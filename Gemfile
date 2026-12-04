source "https://rubygems.org"

# Bundle edge Rails instead: gem "rails", github: "rails/rails", branch: "main"
gem "rails", "~> 8.1.4", ">= 8.1.4.1"
# The modern asset pipeline for Rails [https://github.com/rails/propshaft]
gem "propshaft"
# Use postgresql as the database for Active Record.
# On older Linux deploy hosts, force source builds to avoid glibc mismatch
# from precompiled platform gems.
if RUBY_PLATFORM.include?("linux")
  gem "pg", "~> 1.1", force_ruby_platform: true
  gem "nokogiri", ">= 1.19.5", force_ruby_platform: true
else
  gem "pg", "~> 1.1"
  gem "nokogiri", ">= 1.19.5"
end
# Use the Puma web server [https://github.com/puma/puma]
gem "puma", "~> 8.0", ">= 8.0.2"
# Use JavaScript with ESM import maps [https://github.com/rails/importmap-rails]
gem "importmap-rails"
# Hotwire: Turbo + Stimulus
gem "turbo-rails"
gem "stimulus-rails"
# Tailwind CSS via CLI
gem "tailwindcss-rails"
# HAML templates
gem "haml-rails", "~> 2.1"
# Auditing for dataset and nested record history
gem "audited", "~> 5.8"
# Authorization
gem "cancancan", "~> 3.6"
# OmniAuth authentication
gem "omniauth", "~> 2.1"
gem "omniauth-rails_csrf_protection", "~> 2.0"
gem "omniauth-shibboleth"
# AWS S3 for production file storage
gem "aws-sdk-s3", "~> 1.225", require: false
gem "aws-sdk-ecs", "~> 1.221", require: false
gem "aws-sdk-sqs", "~> 1.105", require: false
# Required by Active Storage variant generation
gem "image_processing", "~> 1.2"
gem "medusa_storage", git: "https://github.com/medusa-project/medusa_storage.git", branch: "databank"
# medusa_storage includes IO::Like as a module; 0.4 changes it to a class.
gem "io-like", "~> 0.3.1"
# Use the legacy application's S3 multipart backend for resumable uploads.
gem "tus-server", "~> 2.3"
# Build JSON APIs with ease [https://github.com/rails/jbuilder]
gem "jbuilder"
# CSV parser/generator (explicit for Ruby 3.4+ compatibility)
gem "csv", "~> 3.3"
# ZIP archive support for download metrics bundle exports
gem "rubyzip", "~> 3.4"
gem "bunny", "~> 2.24", require: false
# Fix bundler-audit vulnerability: Net::IMAP command injection (CVE)
gem "net-imap", ">= 0.6.4.1"
# Keep Net::SSH on a patched release compatible with deployment dependencies
gem "net-ssh", "~> 7.3", ">= 7.3.5"
# Fix CVE in concurrent-ruby reported by CI security scan
gem "concurrent-ruby", ">= 1.3.7"
# Security fixes for transitive HTTP, URL, and HTML parsing dependencies.
gem "addressable", ">= 2.9.1"
gem "rack", ">= 3.2.8"
gem "rails-html-sanitizer", ">= 1.7.2"
gem "loofah", ">= 2.25.3"
# Fix Denial of service via malformed Host header in websocket-driver
gem "websocket-driver", ">= 0.8.2"
# Fix JSON generator heap buffer overflow; Rails 8.1 JSON decoding requires JSON 2.
gem "json", ">= 2.19.9", "< 3"
# Fix Use-After-Free in MessagePack::Buffer#clear
gem "msgpack", ">= 1.8.2"
# Fix CSS sanitizer bypass via incorrect tokenization of bad URLs
gem "crass", ">= 1.0.8"
# HTTP client with digest auth support
gem "curb", "~> 1.0"
gem "signet", "~> 0.21"
# Use Passenger standalone on deployed Rocky hosts
gem "passenger", require: false

# Use Active Model has_secure_password [https://guides.rubyonrails.org/active_model_basics.html#securepassword]
# gem "bcrypt", "~> 3.1.7"

# Windows does not include zoneinfo files, so bundle the tzinfo-data gem
gem "tzinfo-data", platforms: %i[ windows jruby ]

# Use the database-backed adapters for Rails.cache, Active Job, and Action Cable
gem "solid_cache"
gem "solid_queue"
gem "solid_cable"

# Reduces boot times through caching; required in config/boot.rb
gem "bootsnap", require: false

# Deploy this application anywhere as a Docker container [https://kamal-deploy.org]
gem "kamal", require: false

# Add HTTP asset caching/compression and X-Sendfile acceleration to Puma [https://github.com/basecamp/thruster/]
gem "thruster", require: false

group :development, :test do
  # See https://guides.rubyonrails.org/debugging_rails_applications.html#debugging-with-the-debug-gem
  gem "debug", platforms: %i[ mri windows ], require: "debug/prelude"

  # Audits gems for known security defects (use config/bundler-audit.yml to ignore issues)
  gem "bundler-audit", require: false

  # Static analysis for security vulnerabilities [https://brakemanscanner.org/]
  gem "brakeman", "~> 8.1.0", require: false

  # Omakase Ruby styling [https://github.com/rails/rubocop-rails-omakase/]
  gem "rubocop-rails-omakase", require: false
end

group :development do
  # Use console on exceptions pages [https://github.com/rails/web-console]
  gem "web-console"
  gem "letter_opener"

  # Use Capistrano for VM-based deployment parity with legacy databank.
  gem "capistrano-bundler", require: false
  gem "capistrano-passenger", require: false
  gem "capistrano-rails", require: false
  gem "capistrano-rbenv", require: false
  gem "airbrussh", require: false
end

gem "rspec-rails", "~> 8.0", groups: [ :development, :test ]
gem "factory_bot_rails", "~> 6.4", groups: [ :development, :test ]
gem "simplecov", "~> 0.22", require: false, group: :test
