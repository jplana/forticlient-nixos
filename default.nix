# NixOS module for the official Fortinet FortiClient VPN client.
#
# Runs the unmodified FortiClient daemons + Electron GUI via nix-ld, materialises
# the FHS paths FortiClient hardcodes, and wires up the bits that make SAML SSO
# actually work on NixOS (the /usr/bin/xdg-open + fabricagent:// URL-scheme dance).
#
# Enable with:  services.forticlient.enable = true;
{ config, pkgs, lib, ... }:

let
  cfg = config.services.forticlient;

  nixLdLib = "/run/current-system/sw/share/nix-ld/lib";

  # Libraries the unmodified FortiClient binaries (daemons + Electron GUI) need,
  # mirroring the .deb's Depends plus the usual Chromium/Electron runtime set.
  baseLibraries = with pkgs; [
    # base set (a superset of nix-ld's defaults that FortiClient relies on)
    zlib
    zstd
    stdenv.cc.cc
    curl
    openssl
    attr
    libssh
    bzip2
    libxml2
    acl
    libsodium
    util-linux
    xz
    systemd
    # FortiClient daemons + GUI
    glib
    glibc
    gtk3
    gdk-pixbuf
    pango
    cairo
    harfbuzz
    atk
    at-spi2-atk
    at-spi2-core
    dbus
    nss
    nspr
    expat
    cups
    libsecret
    libdrm
    mesa
    alsa-lib
    libxkbcommon
    fontconfig
    freetype
    libnotify # fortitray needs libnotify.so.4 — without it the tray crashes and SAML never pops up
    libayatana-appindicator
  ]
  # The X11 libraries moved from the `xorg` set to top level (xorg.libX11 ->
  # libx11; the old names now warn). Take the new name where it exists and
  # fall back to the old one, so older nixpkgs (e.g. 24.05) still evaluate.
  ++ map ({ new, old }: pkgs.${new} or pkgs.xorg.${old}) [
    { new = "libx11"; old = "libX11"; }
    { new = "libxcb"; old = "libxcb"; }
    { new = "libxcomposite"; old = "libXcomposite"; }
    { new = "libxcursor"; old = "libXcursor"; }
    { new = "libxdamage"; old = "libXdamage"; }
    { new = "libxext"; old = "libXext"; }
    { new = "libxfixes"; old = "libXfixes"; }
    { new = "libxi"; old = "libXi"; }
    { new = "libxrandr"; old = "libXrandr"; }
    { new = "libxrender"; old = "libXrender"; }
    { new = "libxscrnsaver"; old = "libXScrnSaver"; }
    { new = "libxtst"; old = "libXtst"; }
    { new = "libxshmfence"; old = "libxshmfence"; }
  ]
  # Newer nixpkgs split libgbm and the GLVND loader libraries out of mesa.
  # Keep these lookups conditional so the module still evaluates on older
  # nixpkgs (e.g. 24.05, where mesa still provides them).
  ++ lib.optionals (pkgs ? libgbm) [ pkgs.libgbm ]
  ++ lib.optionals (pkgs ? libglvnd) [ pkgs.libglvnd ];

  # The GUI registers FortiClient's ZTNA token (libcertd.so) in the user's NSS
  # database with /usr/bin/modutil. modutil is a Nix binary, so it doesn't look
  # in nix-ld's library directory, and the unpatched libcertd.so needs
  # libstdc++ and friends from there: give it that directory.
  fctModutil = pkgs.writeShellScript "modutil" ''
    export LD_LIBRARY_PATH=${nixLdLib}''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
    exec ${pkgs.nss.tools}/bin/modutil "$@"
  '';

  # gnome-keyring package moved out of the `gnome` scope in newer nixpkgs.
  gnomeKeyringPkg = pkgs.gnome-keyring or pkgs.gnome.gnome-keyring;

  mkNixLdWrapper = name: target: pkgs.writeShellScriptBin name ''
    export NIX_LD="${nixLdLib}/ld.so"
    export NIX_LD_LIBRARY_PATH="${nixLdLib}"
    exec ${target} "$@"
  '';

  # CLI: `forticlient ...`. nix-ld env is set inside the wrapper so it also
  # survives `sudo` (which strips it) and non-login shells.
  fctCli = mkNixLdWrapper "forticlient" "/opt/forticlient/forticlient-cli";
  # GUI: the Electron app (and its embedded SAML/SSO browser).
  fctGui = mkNixLdWrapper "forticlient-gui" "/opt/forticlient/forticlient-cli gui";
  # System tray — resident process that brokers SAML SSO requests.
  fctTray = mkNixLdWrapper "forticlient-tray" "/opt/forticlient/fortitray";
  # URL-scheme handler (see below) — forwards the SAML deep-link into the GUI.
  fctUrlHandler = mkNixLdWrapper "forticlient-url-handler" "/opt/forticlient/gui/FortiClient";

  fctDesktop = pkgs.makeDesktopItem {
    name = "forticlient";
    desktopName = "FortiClient";
    comment = "FortiClient VPN (IPsec / SSL VPN with SAML SSO)";
    exec = "${fctGui}/bin/forticlient-gui";
    icon = "${cfg.package}/opt/forticlient/images/Forticlient.png";
    categories = [ "Network" "Security" ];
    startupNotify = false;
  };

  # THE key fix for SAML on NixOS. When a tunnel needs SAML auth, fortitray runs:
  #   /usr/bin/xdg-open "fabricagent://vpn?tunnelName=<t>&gateway=<g>"
  # The GUI's protocol handler (handleSAMLVPNAuthentication) is the ONLY thing
  # that opens the SAML browser, and it only fires when the GUI binary receives
  # that fabricagent:// URL in argv. So we (1) register a handler for the scheme,
  # routing it to the GUI, and (2) provide /usr/bin/xdg-open (which doesn't exist
  # on NixOS — fortitray hardcodes that absolute path). Without both, the SAML
  # request silently goes nowhere and the connection just hangs "Connecting".
  fctUrlDesktop = pkgs.makeDesktopItem {
    name = "forticlient-url-handler";
    desktopName = "FortiClient URL Handler";
    exec = "${fctUrlHandler}/bin/forticlient-url-handler %u";
    noDisplay = true;
    mimeTypes = [ "x-scheme-handler/fabricagent" "x-scheme-handler/forticlient" ];
  };
in
{
  options.services.forticlient = {
    enable = lib.mkEnableOption "the FortiClient VPN client (IPsec/SSL VPN with SAML SSO)";

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ./package.nix { };
      defaultText = lib.literalExpression "pkgs.callPackage ./package.nix { }";
      description = ''
        The FortiClient package, unpacked from the official .deb. Override to track
        a different release with `.override { version = "…"; sha256 = "…"; }` — see
        "Updating the FortiClient version" in the README.
      '';
    };

    extraLibraries = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      default = [ ];
      example = lib.literalExpression "[ pkgs.somelib ]";
      description = ''
        Extra libraries to expose to FortiClient through nix-ld. Use this if a
        future FortiClient release pulls in a library not already covered.
      '';
    };

    trayAutostart = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Autostart the FortiClient system tray (`fortitray`) on graphical login.
        The tray is what fires the SAML deep-link, so it must be running for SSO
        logins to work. Disable only if you start it some other way.
      '';
    };

    gnomeKeyring = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Enable gnome-keyring for FortiClient's credential keystore. FortiClient
          execs `gnome-keyring-daemon` and expects a "login" collection; without
          it you get a harmless "failed to unlock keyring" warning (the VPN still
          works, you just can't save credentials).
        '';
      };
      pamServices = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ "login" ];
        example = [ "login" "sddm" ];
        description = ''
          PAM services to unlock gnome-keyring on login. The default `[ "login" ]`
          only covers TTY login; for graphical login add your display manager's PAM
          service — e.g. `"sddm"`, `"gdm-password"`, or `"greetd"`. The name must
          match an actually-enabled PAM service to have any effect (an unknown name
          is a silent no-op). Takes effect after a fresh login.
        '';
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [{
      assertion = pkgs.stdenv.hostPlatform.system == "x86_64-linux";
      message = "services.forticlient is only available on x86_64-linux (FortiClient ships x86_64 binaries only).";
    }];

    ###### Run the unmodified glibc binaries ######
    programs.nix-ld.enable = true;
    programs.nix-ld.libraries = baseLibraries ++ cfg.extraLibraries;

    ###### Materialise the FHS paths FortiClient hardcodes ######
    # /opt must be writable (FortiClient writes markers like .fct_ec_registered
    # and the EMS cert there), so copy the store tree out rather than symlinking.
    systemd.tmpfiles.rules = [
      "C /opt/forticlient 0755 root root - ${cfg.package}/opt/forticlient"
      "d /etc/forticlient 0755 root root - -"
      "d /var/lib/forticlient 0755 root root - -"
      "d /run/forticlient 0755 root root - -"
      # Seed the config/registration DB from the package's init copy (idempotent).
      "C /var/lib/forticlient/config.db 0600 root root - ${cfg.package}/opt/forticlient/.config.db.init"
      # fortitray hardcodes /usr/bin/xdg-open (absent on NixOS) to fire the SAML
      # deep-link. NOTE: this writes a global FHS path; on a stock NixOS nothing
      # else owns /usr/bin/xdg-open, but it's a system-wide side-effect.
      "L+ /usr/bin/xdg-open - - - - /run/current-system/sw/bin/xdg-open"
      # More absolute paths FortiClient execs (grep -a -o "/usr/bin/[A-Za-z0-9_.-]*"
      # over gui/resources/app.asar and the daemons). At every start the GUI
      # sets up ~/.pki/nssdb with /usr/bin/certutil and loads the ZTNA token into
      # it with /usr/bin/modutil; without certutil its catch block references an
      # undefined `err`, and the GUI dies with "A JavaScript error occurred in
      # the main process". fortitray runs killall; the GUI runs pkexec and unzip.
      "L+ /usr/bin/certutil - - - - ${pkgs.nss.tools}/bin/certutil"
      "L+ /usr/bin/modutil - - - - ${fctModutil}"
      "L+ /usr/bin/killall - - - - ${pkgs.psmisc}/bin/killall"
      "L+ /usr/bin/pkexec - - - - /run/wrappers/bin/pkexec"
      "L+ /usr/bin/unzip - - - - ${pkgs.unzip}/bin/unzip"
    ];

    # Route FortiClient's URL schemes to our handler (system-wide default).
    xdg.mime.defaultApplications = {
      "x-scheme-handler/fabricagent" = "forticlient-url-handler.desktop";
      "x-scheme-handler/forticlient" = "forticlient-url-handler.desktop";
    };

    ###### Main scheduler daemon (spawns iked/vpn for IPSec, sslvpn for SSL) ######
    systemd.services.forticlient = {
      description = "FortiClient Scheduler (fctsched)";
      wantedBy = [ "multi-user.target" ];
      requires = [ "dbus.service" ];
      after = [ "dbus.service" "network.target" ];
      # Don't restart on every nixos-rebuild: fctsched does `su - <user>` to launch
      # the tray, which holds the activation pty open and makes interactive
      # `nixos-rebuild switch` hang. This also avoids dropping an active VPN tunnel
      # on unrelated rebuilds. Apply service changes manually with:
      #   sudo systemctl restart forticlient
      restartIfChanged = false;
      stopIfChanged = false;
      serviceConfig = {
        Type = "simple";
        ExecStart = "/opt/forticlient/fctsched";
        ExecReload = "${pkgs.coreutils}/bin/kill -HUP $MAINPID";
        Restart = "always";
        RestartSec = 5;
        KillMode = "mixed";
      };
      # System services don't inherit environment.variables, so set nix-ld vars
      # explicitly; PATH gets the runtime tools the VPN daemons shell out to.
      environment = {
        NIX_LD = "${nixLdLib}/ld.so";
        NIX_LD_LIBRARY_PATH = nixLdLib;
      };
      path = with pkgs; [ iptables iproute2 kmod procps ];
    };

    ###### Credential keystore (optional) ######
    services.gnome.gnome-keyring.enable = lib.mkIf cfg.gnomeKeyring.enable true;
    security.pam.services = lib.mkIf cfg.gnomeKeyring.enable
      (lib.genAttrs cfg.gnomeKeyring.pamServices (_: { enableGnomeKeyring = true; }));

    ###### CLI / GUI / tray / handler on PATH ######
    environment.systemPackages = [
      fctCli
      fctGui
      fctTray
      fctDesktop
      fctUrlHandler
      fctUrlDesktop
    ] ++ lib.optional cfg.gnomeKeyring.enable gnomeKeyringPkg;

    # Start the tray on graphical login (needed for the SAML SSO popup).
    environment.etc = lib.mkIf cfg.trayAutostart {
      "xdg/autostart/forticlient-tray.desktop".text = ''
        [Desktop Entry]
        Type=Application
        Name=FortiClient Tray
        Exec=${fctTray}/bin/forticlient-tray
        X-GNOME-Autostart-enabled=true
        NoDisplay=true
      '';
    };
  };
}
