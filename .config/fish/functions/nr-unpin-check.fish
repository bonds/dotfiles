function nr-unpin-check --description "deprecated — forwarded to nr-pins check"
    # Superseded by `nr-pins` (.config/nix/nr-pins), which drives everything from
    # the pin registry .config/nix/flake-pins.json and renders the pin block in
    # flake.nix from it, instead of the hand-written spec table that used to
    # live here. The old table hardcoded both the inputs and the packages they
    # were pinned for; the registry generalises that (any number of pins, any
    # package names) and is written by `nr --update` itself when a build fails.
    #
    # Kept as a one-line forwarder so an already-running `nr`, or a shell with
    # this function still loaded, behaves identically.
    bash $HOME/.config/nix/nr-pins check
end
