{
  config,
  pkgs,
  lib,
  ...
}: {
  config = lib.mkIf config.mixins.base.enable {
    # Enable the X11 windowing system.
    services.xserver.enable = true;

    programs.firefox.enable = true;

    # Configure keymap in X11
    services.xserver = {
      xkb.variant = "";
      xkb.layout = "us";
    };

    # Enable sound with pipewire.
    services.pulseaudio.enable = false;
    security.rtkit.enable = true;
    services.pipewire = {
      enable = true;
      alsa.enable = true;
      alsa.support32Bit = true;
      pulse.enable = true;
      # If you want to use JACK applications, uncomment this
      #jack.enable = true;

      # use the example session manager (no others are packaged yet so this is enabled by default,
      # no need to redefine it in your config for now)
      #media-session.enable = true;
    };

    # Enable CUPS to print documents.
    services.printing.enable = true;

    fonts = {
      fontDir.enable = true;

      enableDefaultPackages = true;
      packages = with pkgs; [
        ubuntu-classic
        vazir-fonts
        noto-fonts
        noto-fonts-cjk-sans
        noto-fonts-color-emoji
        liberation_ttf
        fira-code
        fira-code-symbols
        mplus-outline-fonts.githubRelease
        dina-font
        proggyfonts
        terminus_font
        source-code-pro
      ];
    };

    fonts.fontconfig = {
      enable = true;
      defaultFonts = {
        serif = ["Noto Serif"];
        sansSerif = ["Noto Sans" "Ubuntu"];
        monospace = ["Noto Sans Mono" "Ubuntu Mono"];
        emoji = ["Noto Color Emoji"];
      };
    };

    programs.appimage = {
      enable = true;
      binfmt = true;
    };

    # Set your time zone.
    time.timeZone = "America/Los_Angeles";
  };
}
