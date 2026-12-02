@echo off
rem Build VARSITY.EXE with Turbo C++ 3.0 (small model). OpenWatcom:
rem     wcl -q -bt=dos -ms -0 -os -s -fe=VARSITY.EXE varsity.c
rem Run inside a DOS environment with Turbo C's BIN on the PATH and
rem INCLUDE/LIB pointing at the Turbo C INCLUDE and LIB directories, e.g.:
rem     set PATH=E:\BIN
rem     set INCLUDE=E:\INCLUDE
rem     set LIB=E:\LIB
tcc -ms varsity.c
