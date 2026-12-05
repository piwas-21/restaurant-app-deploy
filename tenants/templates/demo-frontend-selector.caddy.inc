	@demoCandidate file {
		root /etc/caddy/tenants/.demo-frontend-handover
		try_files /selected
	}
	map {time.now.unix} {demo_archive_bucket} {
		~^([0-9]+)[0-9][0-9]$ "b-${1}"
		default not-a-bucket
	}
	@demoImmutableAsset {
		method GET HEAD
		# Match literal or canonically escaped Next.js paths before looking up the
		# approved old-only inventory. The archive never contains arbitrary files.
		expression <<CEL
		    {path}.matches(r'^/_next/static/([-a-zA-Z0-9_@()\[\]][-a-zA-Z0-9_.@()\[\]]{0,127}/)*[-a-zA-Z0-9_@()\[\]][-a-zA-Z0-9_.@()\[\]]{0,127}$')
		    && [{path}, {path}.replace("[", "%5B").replace("]", "%5D").replace("@", "%40").replace("(", "%28").replace(")", "%29")]
		        .exists(p, {uri} == p || {uri}.startsWith(p + "?"))
		CEL
	}
	handle @demoCandidate {
		reverse_proxy @demoImmutableAsset frontend-demo-b:3000 {
			@demoAssetMiss status 404
			handle_response @demoAssetMiss {
				route {
					@demoArchived file {
						root /srv/tenants/demo/frontend-assets/selector
						try_files /{demo_archive_bucket}{path}
					}
					handle @demoArchived {
						route {
							rewrite * {file_match.relative}
							header {
								Cache-Control "private, no-store"
								X-Content-Type-Options nosniff
								match status 200 206 304
							}
							file_server {
								root /srv/tenants/demo/frontend-assets/selector
							}
						}
					}
					copy_response
				}
			}
		}
		reverse_proxy frontend-demo-b:3000
	}
