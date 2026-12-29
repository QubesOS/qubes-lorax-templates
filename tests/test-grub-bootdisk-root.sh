#!/bin/bash
# Check that the installer GRUB configs boot the installer from the device
# they were started from, even when another disk carries the same volume
# label.
#
# For every boot geometry a stray disk (ISO9660 in the first GPT partition,
# same volume label, marked STRAY_DISK) is attached next to the installer
# medium (marked INSTALLER_MEDIA).  The rendered grub2-{efi,bios}.cfg runs in
# QEMU and the test reads back which device ended up as $root.
#
# Needs: grub-mkimage, grub-script-check, xorriso, sgdisk, mkfs.vfat, mtools,
# qemu-system-x86_64 and OVMF.  Exit status 77 means a tool is missing.
#
# Optional overrides: TEMPLATES, GRUB_MKIMAGE, GRUB_SCRIPT_CHECK, GRUB_EFI_DIR,
# GRUB_PC_DIR, OVMF_CODE, OVMF_VARS, BOOTX64_EFI (use this image instead of
# building one from the grub_modules list in efi.tmpl), WORKDIR.

set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
templates=${TEMPLATES:-$here/../templates}
label=QUBES-R4-3-2-X86-64
xen=/images/pxeboot/xen.gz

first_of() {
    local c
    for c in "$@"; do
        if command -v "$c" >/dev/null 2>&1 || [ -e "$c" ]; then
            echo "$c"
            return
        fi
    done
}

mkimage=${GRUB_MKIMAGE:-$(first_of grub2-mkimage grub-mkimage)}
script_check=${GRUB_SCRIPT_CHECK:-$(first_of grub2-script-check grub-script-check)}
efi_dir=${GRUB_EFI_DIR:-$(first_of /usr/lib/grub/x86_64-efi /usr/lib64/grub/x86_64-efi)}
pc_dir=${GRUB_PC_DIR:-$(first_of /usr/lib/grub/i386-pc /usr/lib64/grub/i386-pc)}
ovmf_code=${OVMF_CODE:-$(first_of /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/edk2/ovmf/OVMF_CODE.fd)}
ovmf_vars=${OVMF_VARS:-$(first_of /usr/share/OVMF/OVMF_VARS_4M.fd /usr/share/edk2/ovmf/OVMF_VARS.fd)}

for tool in xorriso sgdisk mkfs.vfat mcopy qemu-system-x86_64; do
    command -v "$tool" >/dev/null || { echo "SKIP: $tool not found"; exit 77; }
done
for var in mkimage script_check efi_dir pc_dir ovmf_code ovmf_vars; do
    [ -n "${!var}" ] || { echo "SKIP: $var not found"; exit 77; }
done

if [ -n "${WORKDIR:-}" ]; then
    work=$WORKDIR
    mkdir -p "$work"
else
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
fi

# Same substitutions as the replace lines in efi.tmpl and x86.tmpl.
render() {
    sed -e 's/@PRODUCT@/Qubes OS/g' -e 's/@VERSION@/4.3.2/g' \
        -e 's/@KERNELNAME@/vmlinuz/g' -e "s|@XENPATH@|$xen|g" \
        -e 's|@KERNELPATH@|/images/pxeboot/vmlinuz|g' \
        -e 's|@INITRDPATH@|/images/pxeboot/initrd.img|g' \
        -e "s|@ROOT@|inst.repo=hd:LABEL=$label|g" "$1" > "$2"
}

for fw in efi bios; do
    render "$templates/config_files/x86/grub2-$fw.cfg" "$work/$fw.cfg"
    if grep -q '@[A-Z_]*@' "$work/$fw.cfg"; then
        echo "FAIL: unreplaced placeholder in rendered grub2-$fw.cfg"
        grep -n '@[A-Z_]*@' "$work/$fw.cfg"
        exit 1
    fi
    "$script_check" "$work/$fw.cfg"
done

# Prints the device in $root and the marker of the medium it holds.
cat > "$work/grub.cfg" <<'EOF'
insmod serial
insmod terminal
serial --unit=0 --speed=115200
terminal_input serial
terminal_output serial
echo "GRUB_START root=$root prefix=$prefix"
source "$prefix/boot.cfg"
echo "GRUB_RESULT root=$root"
cat "($root)/MARKER"
echo "GRUB_END"
reboot
EOF

# BOOTX64.EFI as built by efi.tmpl (the 2.06 modules in Qubes match the shipped one).
if [ -n "${BOOTX64_EFI:-}" ]; then
    cp "$BOOTX64_EFI" "$work/BOOTX64.EFI"
else
    modules=$(sed -n '/^grub_modules = "/,/^grub_modules += /p' "$templates/efi.tmpl" |
        sed -e 's/^grub_modules *\(+\)\{0,1\}= *"//' -e 's/[\\"]//g' | tr -s '[:space:]' ' ')
    # shellcheck disable=SC2086
    "$mkimage" -d "$efi_dir" -O x86_64-efi -o "$work/BOOTX64.EFI" -p /EFI/BOOT $modules
fi
"$mkimage" -d "$pc_dir" -O i386-pc-eltorito -o "$work/eltorito.img" -p /boot/grub2 iso9660 biosdisk

# Installer medium: hybrid ISO laid out like the one qubes-builderv2 builds.
tree=$work/installer
mkdir -p "$tree/images/pxeboot" "$tree/EFI/BOOT" "$tree/boot/grub2"
echo INSTALLER_MEDIA > "$tree/MARKER"
for f in xen.gz vmlinuz initrd.img; do echo INSTALLER_MEDIA > "$tree/images/pxeboot/$f"; done
cp "$work/eltorito.img" "$tree/images/eltorito.img"
cp "$work/BOOTX64.EFI" "$work/grub.cfg" "$tree/EFI/BOOT/"
cp "$work/efi.cfg" "$tree/EFI/BOOT/boot.cfg"
cp "$work/grub.cfg" "$tree/boot/grub2/grub.cfg"
cp "$work/bios.cfg" "$tree/boot/grub2/boot.cfg"
truncate -s 5M "$work/efiboot.img"
mkfs.vfat -n ANACONDA "$work/efiboot.img" >/dev/null
mmd -i "$work/efiboot.img" ::EFI ::EFI/BOOT
mcopy -i "$work/efiboot.img" "$tree/EFI/BOOT/BOOTX64.EFI" "$tree/EFI/BOOT/grub.cfg" \
    "$tree/EFI/BOOT/boot.cfg" ::EFI/BOOT/
cp "$work/efiboot.img" "$tree/images/efiboot.img"
xorriso -as mkisofs -quiet -o "$work/installer.iso" -R -J -V "$label" \
    --grub2-mbr "$pc_dir/boot_hybrid.img" --mbr-force-bootable --gpt-iso-bootable \
    -partition_offset 16 -append_partition 2 0xef "$work/efiboot.img" \
    -iso_mbr_part_type EBD0A0A2-B9E5-4433-87C0-68B6B72699C7 -appended_part_as_gpt \
    -c boot.cat --boot-catalog-hide \
    -b images/eltorito.img -no-emul-boot -boot-load-size 4 -boot-info-table --grub2-boot-info \
    -eltorito-alt-boot -e '--interval:appended_partition_2:all::' -no-emul-boot \
    -graft-points .="$tree" boot/grub2/i386-pc="$pc_dir" 2>/dev/null

# Stray disk: GPT with an ISO9660 volume of the same label in partition 1.
stray_tree=$work/stray
mkdir -p "$stray_tree/images/pxeboot"
echo STRAY_DISK > "$stray_tree/MARKER"
for f in xen.gz vmlinuz initrd.img; do echo STRAY_DISK > "$stray_tree/images/pxeboot/$f"; done
xorriso -as mkisofs -quiet -o "$work/stray.iso" -R -J -V "$label" "$stray_tree" 2>/dev/null
rm -f "$work/stray.img"
truncate -s 8M "$work/stray.img"
sgdisk -n 1:2048:0 -t 1:0700 "$work/stray.img" >/dev/null
dd if="$work/stray.iso" of="$work/stray.img" bs=512 seek=2048 conv=notrunc status=none

run_qemu() { # name firmware qemu-args...
    local name=$1 fw=$2 log=$work/$1.log
    shift 2
    local fwargs=()
    if [ "$fw" = uefi ]; then
        cp "$ovmf_vars" "$work/$name.vars"
        fwargs=(-drive "if=pflash,format=raw,unit=0,readonly=on,file=$ovmf_code"
                -drive "if=pflash,format=raw,unit=1,file=$work/$name.vars")
    fi
    timeout 300 qemu-system-x86_64 -machine q35 -accel tcg -m 512 -display none -no-reboot \
        -serial "file:$log" "${fwargs[@]}" \
        -drive "id=inst,if=none,format=raw,snapshot=on,file=$work/installer.iso" \
        -drive "id=stray,if=none,format=raw,snapshot=on,file=$work/stray.img" "$@" \
        >"$work/$name.qemu" 2>&1 || true
}

fail=0
check() { # name
    local name=$1 log=$work/$1.log result marker
    result=$(grep -a -o 'GRUB_RESULT root=[^ ]*' "$log" | tr -d '\r' || true)
    marker=$(grep -a -o -E 'INSTALLER_MEDIA|STRAY_DISK' "$log" | tail -n 1 || true)
    if [ "$marker" = INSTALLER_MEDIA ]; then
        echo "PASS $name: ${result:-no result} boots $marker"
    else
        echo "FAIL $name: ${result:-no result} boots ${marker:-nothing}"
        fail=1
    fi
}

xhci=(-device "qemu-xhci,id=xhci")
usb() { echo "usb-storage,bus=xhci.0,port=$1,drive=$2${3:-}"; }
ahci=(-device "ich9-ahci,id=ahci")

run_qemu uefi-two-usb uefi "${xhci[@]}" -device "$(usb 1 stray ,bootindex=1)" -device "$(usb 2 inst ,bootindex=0)"
run_qemu uefi-virtio-scsi-and-usb uefi "${xhci[@]}" -device virtio-scsi-pci,id=scsi \
    -device scsi-hd,bus=scsi.0,drive=stray,bootindex=1 -device "$(usb 1 inst ,bootindex=0)"
run_qemu uefi-nvme-and-cdrom uefi "${ahci[@]}" -device nvme,serial=stray,drive=stray,bootindex=1 \
    -device ide-cd,bus=ahci.0,drive=inst,bootindex=0
run_qemu uefi-usb-only uefi "${xhci[@]}" -device "$(usb 1 inst ,bootindex=0)"
run_qemu uefi-nvme-and-usb uefi "${xhci[@]}" -device nvme,serial=stray,drive=stray,bootindex=1 \
    -device "$(usb 1 inst ,bootindex=0)"
run_qemu bios-sata-and-cdrom bios "${ahci[@]}" -device ide-hd,bus=ahci.0,drive=stray,bootindex=1 \
    -device ide-cd,bus=ahci.1,drive=inst,bootindex=0
run_qemu bios-sata-and-usb bios "${xhci[@]}" "${ahci[@]}" -device ide-hd,bus=ahci.0,drive=stray,bootindex=1 \
    -device "$(usb 1 inst ,bootindex=0)"
run_qemu bios-cdrom-only bios "${ahci[@]}" -device ide-cd,bus=ahci.0,drive=inst,bootindex=0

for name in uefi-two-usb uefi-virtio-scsi-and-usb uefi-nvme-and-cdrom uefi-usb-only \
    uefi-nvme-and-usb bios-sata-and-cdrom bios-sata-and-usb bios-cdrom-only; do
    check "$name"
done
exit "$fail"
