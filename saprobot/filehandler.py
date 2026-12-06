import os
import shutil
import re
import time
from watchdog.events import FileSystemEventHandler
from database import DatabaseOperations
from datetime import datetime
import subprocess

class FileHandler(FileSystemEventHandler):
    def __init__(self, source_dir, success_dir, failed_dir, no_plate_dir, processed_files=None, dir_name=None):
        self.source_dir = source_dir
        self.success_dir = success_dir
        self.failed_dir = failed_dir
        self.no_plate_dir = no_plate_dir
        self.dir_name = dir_name
        self.processed_files = processed_files if processed_files is not None else set()
        self.last_processed_time = {}

    def get_entry_type_numeric(self, entry_type):
        if entry_type == "teher_be":
            return 1
        elif entry_type == "porta_be":
            return 3
        else:
            return None

    def safe_move(self, src, dst, attempts=5, delay=2):
        for attempt in range(attempts):
            try:
                shutil.move(src, dst)
                print(f"Fájl sikeresen áthelyezve: {src} -> {dst}")
                return True
            except PermissionError as e:
                print(f"PermissionError: {e}. Próbálkozás újra {attempt + 1}/{attempts} alkalommal")
                time.sleep(delay)
        print(f"Sikertelen áthelyezés ennyi próbálkozás után: {src}")
        return False

    def on_created(self, event):
        if event.is_directory:
            print(f"Mappa figyelmen kívül hagyva: {event.src_path}")
            return
        
        time.sleep(3)

        filepath = event.src_path
        filename = os.path.basename(filepath)

        _, file_extension = os.path.splitext(filename)
        if file_extension.lower() != '.jpg':
            print(f"Nem JPG fájl, figyelmen kívül hagyva: {filename}")
            return

        if filename in self.processed_files:
            print(f"A fájl már feldolgozásra került: {filename}")
            return

        current_time = time.time()
        if filename in self.last_processed_time:
            elapsed_time = current_time - self.last_processed_time[filename]
            if elapsed_time < 5:
                print(f"A fájl már feldolgozásra került az elmúlt 5 másodpercben: {filename}")
                return

        match = re.search(r'(teher_be|porta_be)_([A-Z0-9-]+)', filename)
        actual_time = datetime.now().strftime("%Y-%m-%d %H:%M:%S")

        try:
            if match:
                entry_type = match.group(1)
                raw_plate_number = match.group(2)
                plate_number = raw_plate_number.replace('-', '')
                normalized_filename = filename.replace(raw_plate_number, plate_number, 1)
                print(f"[{actual_time}] Rendszám felismerve: {plate_number}, Sorompó: {entry_type}")

                # exe futtatás
                if entry_type == "porta_be":
                    exe_path = "C:\\display"
                    exe_name = "rendszam_porta.exe"
                    exe_modul = "-plate"
                    full_exe_path = os.path.join(exe_path, exe_name)
                    try:
                        print(f"{full_exe_path}, {exe_modul}, {plate_number}")
                        subprocess.run([full_exe_path, exe_modul, plate_number], check=True)
                        print(f"[{actual_time}] Az exe futtatva, rendszám: {plate_number}")
                    except subprocess.CalledProcessError as e:
                        print(f"[{actual_time}] Hiba történt az exe futtatásakor: {e}")
                    except FileNotFoundError:
                        print(f"[{actual_time}] A megadott exe nem található: {full_exe_path}")
                elif entry_type == "teher_be":
                    exe_path = "C:\\display"
                    exe_name = "rendszam.exe"
                    exe_modul = "-plate"
                    full_exe_path = os.path.join(exe_path, exe_name)
                    try:
                        print(f"{full_exe_path}, {exe_modul}, {plate_number}")
                        subprocess.run([full_exe_path, exe_modul, plate_number], check=True)
                        print(f"[{actual_time}] Az exe futtatva, rendszám: {plate_number}")
                    except subprocess.CalledProcessError as e:
                        print(f"[{actual_time}] Hiba történt az exe futtatásakor: {e}")
                    except FileNotFoundError:
                        print(f"[{actual_time}] A megadott exe nem található: {full_exe_path}")

                if len(plate_number) >= 6:
                    location_code = self.dir_name.split('-')[0]
                    success_flag = 1

                    entry_type_numeric = self.get_entry_type_numeric(entry_type)
                    if entry_type_numeric is None:
                        print(f"[{actual_time}] Ismeretlen sorompó: {entry_type}, kihagyás.")
                        return

                    self.processed_files.add(filename)

                    DatabaseOperations().Databasevalidate(plate_number, location_code, entry_type_numeric, success_flag)
                    print(f"[{actual_time}] Sikeresen feldolgozva. Rendszám: {plate_number}, Gyár: {location_code}, Sorompó: {entry_type_numeric}")

                    if self.safe_move(filepath, os.path.join(self.success_dir, normalized_filename)):
                        print(f"[{actual_time}] A fájl áthelyezve a SUCCESS mappába: {normalized_filename}")
                else:
                    location_code = self.dir_name.split('-')[0]
                    success_flag = 0

                    entry_type_numeric = self.get_entry_type_numeric(entry_type)
                    if entry_type_numeric is None:
                        print(f"[{actual_time}] Ismeretlen sorompó: {entry_type}, kihagyás.")
                        return

                    self.processed_files.add(filename)

                    DatabaseOperations().Databasevalidate(plate_number, location_code, entry_type_numeric, success_flag)
                    if self.safe_move(filepath, os.path.join(self.failed_dir, normalized_filename)):
                        print(f"[{actual_time}] A fájl áthelyezve a FAILED mappába: {normalized_filename}")
            else:
                location_code = self.dir_name.split('-')[0]
                success_flag = 0
                plate_number = "NA"
                print(f"[{actual_time}] A rendszámot vagy a sorompót nem sikerült felismerni.")

                self.processed_files.add(filename)

                DatabaseOperations().Databasevalidate(plate_number, location_code, 0, success_flag)
                if self.safe_move(filepath, os.path.join(self.no_plate_dir, filename)):
                    print(f"[{actual_time}] A fájl áthelyezve a NO_PLATE mappába: {filename}")

            self.last_processed_time[filename] = current_time

        except FileNotFoundError:
            print(f"[{actual_time}] Fájl nem található vagy már áthelyezte: {filename}")
