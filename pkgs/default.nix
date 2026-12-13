{ pkgs }:
let
  voice-overlay = pkgs.callPackage ./voice-overlay { };
in
{
  record-border = pkgs.callPackage ./record-border { };
  sysmenu = pkgs.callPackage ./sysmenu { };
  tray-host = pkgs.callPackage ./tray-host { };
  inherit voice-overlay;
  voice-input = pkgs.callPackage ./voice-input { inherit voice-overlay; };
}