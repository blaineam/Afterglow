#!/usr/bin/perl
# A UDP port carried over a command's pipes, each datagram with its length in front. Used by
# stream_vm.mjs to join a phone in the Simulator to a streamer in a VM that has no network.
#   udp_over_pipe.pl HOST:PORT COMMAND...
# COMMAND carries the pipes to the other end, which is stream_vm_bridge.ps1.
use strict;
use warnings;
use IO::Socket::INET;
use IO::Select;
use IPC::Open2;

my ($address, @command) = @ARGV;
my $socket = IO::Socket::INET->new(LocalAddr => $address, Proto => 'udp') or die "listen $address: $!\n";
my $child = open2(my $out_of_command, my $into_command, @command);
my ($in, $out, $peer) = ($out_of_command, $into_command);
binmode $in;
binmode $out;
$SIG{PIPE} = sub { exit 0 };
$SIG{TERM} = $SIG{INT} = sub { kill 'TERM', $child; exit 0 };

my $select = IO::Select->new($socket, $in);
my $waiting = '';
while (1) {
    for my $ready ($select->can_read) {
        if (fileno($ready) == fileno($socket)) {
            my $datagram;
            my $from = $socket->recv($datagram, 65535);
            next unless defined $from;
            $peer = $from;
            my $message = pack('n', length $datagram) . $datagram;
            while (length $message) {
                my $n = syswrite($out, $message);
                defined $n or exit 0;
                substr($message, 0, $n) = '';
            }
        } else {
            sysread($in, $waiting, 65536, length $waiting) or exit 0;
            while (length $waiting >= 2) {
                my $size = unpack('n', $waiting);
                last if length($waiting) < 2 + $size;
                my $datagram = substr($waiting, 2, $size);
                substr($waiting, 0, 2 + $size) = '';
                $socket->send($datagram, 0, $peer) if defined $peer;
            }
        }
    }
}
