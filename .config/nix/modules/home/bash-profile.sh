# Login-shell PATH repair for macOS.
#
# /etc/profile runs path_helper, which moves /usr/bin and the other /etc/paths
# entries ahead of the Nix profile directories. Because nix-darwin's
# __NIX_DARWIN_SET_ENVIRONMENT_DONE is already exported, /etc/bashrc then skips
# re-sourcing set-environment, so a login shell resolves /usr/bin/python3 (3.9)
# and macOS curl ahead of the Nix tools. Put the Nix profile directories back in
# front, in set-environment order, without duplicating entries.
case "${__NIX_DARWIN_SET_ENVIRONMENT_DONE:-}" in
1)
	_nix_bin="$HOME/.nix-profile/bin"
	_hm_bin="/etc/profiles/per-user/$(id -un)/bin"
	_rest=""
	_rest_path=$PATH
	while [ -n "$_rest_path" ]; do
		case "$_rest_path" in
		*:*) _dir=${_rest_path%%:*}; _rest_path=${_rest_path#*:} ;;
		*) _dir=$_rest_path; _rest_path="" ;;
		esac
		case "$_dir" in
		"$_nix_bin"|"$_hm_bin"|/run/current-system/sw/bin|/nix/var/nix/profiles/default/bin|"") ;;
		*) _rest="${_rest:+$_rest:}$_dir" ;;
		esac
	done
	PATH="$_nix_bin:$_hm_bin:/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin${_rest:+:$_rest}"
	export PATH
	unset _nix_bin _hm_bin _rest _rest_path _dir
	;;
esac
